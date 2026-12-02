package ui

import (
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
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
	localScope      int    // 0 = All, 1 = Routing groups, 2 = Standard models
	manualAddOpen   bool
	editingModelIdx int // 1-based index of inline-expanded model editor; 0 = none
	editModelCtx    string
	editModelMaxTok string
	catalogAgent    string
	catalogQuery    string
	catalogList     ui.ListState

	modelAgentPopKey  string
	modelAgentPopOpen bool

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

func (s *desktop) totalCatalogModelCount() int {
	total := 0
	for _, desc := range domain.RegisteredRuntimes() {
		total += len(s.runtimeModels(desc.ID))
	}
	return total
}

// Tab 10: Model Providers — Unified Kephal Liquid Glass single-column layout
// (top inline provider card strip + full-width modular frosted glass cards, zero jarring 3rd column).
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
			ui.Row(c).Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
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

	// Top inline provider selector strip with integrated Agent filter & optional search
	selectedOrder := s.settingsProviderStrip(c, p, providers, selectedIdx, narrow)

	// Directional horizontal reveal animation when switching providers (matches Agent Providers tab)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	subProg, subDir, _ := s.settingsSubAnim.eval(c, "mp:"+s.mp.selectedID, selectedOrder, settingsSubRevealDur, reduceMotion, s.themeWave.active)
	detailWrap := ui.Column(c.Key("mp-detail-" + s.mp.selectedID)).FillWidth().Gap(16)
	if subProg < 0.999 {
		detailWrap.Translate((1-subProg)*14*subDir, 0).Opacity(0.18 + 0.82*subProg)
	}
	detailWrap.Children(func() {
		switch s.mp.selectedID {
		case builtinCodexProviderID:
			s.settingsBuiltinCodexDetail(c, p, narrow)
		case modelCatalogID:
			s.settingsAgentModelCatalog(c, p, narrow)
		case localMagpieCatalogID:
			s.settingsLocalMagpieCatalog(c, p, narrow)
		default:
			if selectedIdx >= 0 && selectedIdx < len(providers) {
				s.settingsProviderDetailEditor(c, p, selectedIdx, narrow)
			}
		}
	})
}

// --- Top Provider Card Strip (matches Agent Providers card strip language) ---

type mpStripCardItem struct {
	id       string
	key      string
	label    string
	title    string
	sub      string
	logoSlug string
	useLayer bool
	dotColor *ui.Color
	countStr string
	active   bool
	onClick  func()
}

func (s *desktop) settingsProviderStrip(c *ui.Context, p palette, providers []domain.CustomModelProvider, selectedIdx int, narrow bool) int {
	if s.mp.agentFilter != "" && !domain.IsCustomProviderEligibleRuntime(s.mp.agentFilter) {
		s.mp.agentFilter = ""
	}
	codexAcc := s.resolvedCodexHostAccount()
	codexLoggedIn := codexAcc != nil && codexAcc.LoggedIn
	bridgeOn := s.settingsDraft.IsCodexPiBridgeEnabled()
	nativeCodexCount := len(s.detectedNativeCodexModels())
	syncedIDs := codexSyncedRuntimeIDs()
	hasLocalMagpie := s.configuredLocalMagpie(providers) >= 0
	magpieSt := s.mp.magpieStatus

	agentFilter := strings.ToLower(strings.TrimSpace(s.mp.agentFilter))
	searchQ := strings.ToLower(strings.TrimSpace(s.mp.providerSearch))

	reduceMotion := s.reduceMotion(c)

	// Compact strip header: "Providers" + uniform Agent filter pills + optional search
	stripWrap := ui.Column(c.Key("mp-provider-strip-wrap")).FillWidth().Gap(10)
	stripWrap.Children(func() {
		ui.Row(c.Key("mp-strip-toolbar")).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
			ui.Text(c, s.tr("Providers")).FontSize(12).FontWeight(620).TextColor(p.TextSubtle).Padding(0, 4, 0, 2).SingleLine()

			// Subtle separator dot
			ui.Box(c).Size(3, 3).Radius(2).Background(p.BorderStrong).Shrink(0)

			ui.Text(c, s.tr("Agent filter")).FontSize(11.5).FontWeight(540).TextColor(p.TextSubtle).SingleLine()

			// Uniform frosted glass filter pills (identical visual grammar to Extensions Agent Lens)
			s.mpAgentLensPill(c, p, "mp-agent-filter-clear", "", s.tr("All"), s.mp.agentFilter == "", func() {
				s.mp.agentFilter = ""
			})
			for _, desc := range domain.CustomProviderRuntimes() {
				rt := desc.ID
				active := s.mp.agentFilter == rt
				s.mpAgentLensPill(c, p, "mp-compat-"+rt, rt, runtimeName(rt), active, func() {
					if s.mp.agentFilter == rt {
						s.mp.agentFilter = ""
					} else {
						s.mp.agentFilter = rt
					}
				})
			}

			ui.Spacer(c)

			if len(providers) >= 4 || searchQ != "" {
				ui.Box(c).Width(196).Shrink(0).Children(func() {
					s.mpSearchBar(c, p, "mp-rail-search", &s.mp.providerSearch, s.tr("Search providers…"), 28)
				})
			}
		})

		// Build uniform provider strip items
		var items []mpStripCardItem

		// 1. All models overview card
		if searchQ == "" {
			totalModels := s.totalCatalogModelCount()
			cnt := ""
			if totalModels > 0 {
				cnt = strconv.Itoa(totalModels)
			}
			items = append(items, mpStripCardItem{
				id:       modelCatalogID,
				key:      "mp-rail-catalog",
				label:    s.tr("All models"),
				title:    s.tr("All models"),
				sub:      s.tr("Cross-agent overview"),
				useLayer: true,
				countStr: cnt,
				active:   s.mp.selectedID == modelCatalogID,
				onClick:  func() { s.selectModelProvider(modelCatalogID) },
			})
		}

		// 2. Built-in OpenAI (Codex) bridge source
		if (agentFilter == "" || agentFilter == "codex" || (bridgeOn && slices.Contains(syncedIDs, agentFilter))) &&
			(searchQ == "" || strings.Contains("openai codex", searchQ)) {
			dot := p.TextSubtle.Alpha(0.42)
			sub := s.tr("Codex not signed in")
			if codexLoggedIn {
				dot = p.Success
				sub = fmt.Sprintf("%s · %s", s.tr("Built-in bridge"), fmt.Sprintf(s.tr("%d models"), nativeCodexCount))
			} else if nativeCodexCount > 0 {
				sub = fmt.Sprintf(s.tr("%d models"), nativeCodexCount)
			}
			items = append(items, mpStripCardItem{
				id:       builtinCodexProviderID,
				key:      "mp-rail-builtin-codex",
				label:    "OpenAI (Codex)",
				title:    "OpenAI (Codex)",
				sub:      sub,
				logoSlug: "openai",
				dotColor: &dot,
				active:   s.mp.selectedID == builtinCodexProviderID,
				onClick:  func() { s.selectModelProvider(builtinCodexProviderID) },
			})
		}

		// 3. Discovered local Magpie Gateway (when not yet configured as a custom provider)
		if !hasLocalMagpie &&
			(agentFilter == "" || domain.ProviderAPISupportsRuntime(domain.ProviderAPIMagpie, agentFilter)) &&
			(searchQ == "" || strings.Contains("magpie", searchQ)) {
			mRunning := magpieSt != nil && magpieSt.Running
			mInstalled := magpieSt != nil && magpieSt.Installed
			dot := p.TextSubtle.Alpha(0.42)
			sub := s.tr("Local multi-protocol gateway")
			switch {
			case mRunning:
				dot = p.Success
				if magpieSt.Version != "" {
					sub = fmt.Sprintf("v%s · %s", magpieSt.Version, fmt.Sprintf(s.tr("%d models"), magpieSt.ModelCount))
				} else {
					sub = fmt.Sprintf(s.tr("%d models"), magpieSt.ModelCount)
				}
			case mInstalled:
				dot = p.Warning
				sub = s.tr("Not running")
			}
			items = append(items, mpStripCardItem{
				id:       localMagpieCatalogID,
				key:      "mp-rail-quick-magpie",
				label:    s.tr("Magpie (Local Gateway)"),
				title:    s.tr("Magpie"),
				sub:      sub,
				logoSlug: "magpie",
				dotColor: &dot,
				active:   s.mp.selectedID == localMagpieCatalogID,
				onClick: func() {
					s.selectModelProvider(localMagpieCatalogID)
					s.detectLocalMagpieAsync()
				},
			})
		}

		// 4. Configured Custom Providers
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
			enabledCnt := 0
			for _, m := range prov.Models {
				if m.Enabled {
					enabledCnt++
				}
			}
			dot := p.TextSubtle.Alpha(0.42)
			if prov.Enabled {
				dot = p.Success
			}
			sub := fmt.Sprintf("%s · %s", providerProtocolShortLabelFor(s, prov.API), fmt.Sprintf(s.tr("%d models"), enabledCnt))
			provID := prov.ID
			items = append(items, mpStripCardItem{
				id:       provID,
				key:      "mp-rail-" + provID,
				label:    prov.Name,
				title:    prov.Name,
				sub:      sub,
				logoSlug: provID,
				dotColor: &dot,
				active:   idx == selectedIdx && s.mp.selectedID != builtinCodexProviderID && s.mp.selectedID != modelCatalogID && s.mp.selectedID != localMagpieCatalogID,
				onClick:  func() { s.selectModelProvider(provID) },
			})
		}

		const cardH float32 = 58
		if len(items) == 0 {
			beginGridReflow(c, stripWrap, "mp-provider-grid", nil, 0, cardH, 8, narrow, reduceMotion, s.themeWave.active)
			ui.Row(c.Key("mp-provider-empty")).FillWidth().Padding(14, 16).Radius(12).AlignItems(ui.Center).Justify(ui.Center).
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
				Transition(searchEmptyStateTransition(p, reduceMotion, s.themeWave.active)).Children(func() {
				ui.Text(c, s.tr("No matching providers")).FontSize(12.5).TextColor(p.TextSubtle)
			})
			return
		}

		cols := len(items)
		if narrow {
			cols = min(len(items), 2)
		} else if cols > 4 {
			cols = 4
		} else if cols < 3 {
			cols = 3
		}
		itemIDs := make([]string, len(items))
		for i, it := range items {
			itemIDs[i] = it.id
		}
		reflow := beginGridReflow(c, stripWrap, "mp-provider-grid", itemIDs, cols, cardH, 8, narrow, reduceMotion, s.themeWave.active)

		ui.Column(c.Key("mp-provider-strip")).FillWidth().Gap(8).Children(func() {
			for rowStart := 0; rowStart < len(items); rowStart += cols {
				rowEnd := min(rowStart+cols, len(items))
				rowIdx := rowStart / cols
				ui.Row(c.Key(fmt.Sprintf("mp-provider-row-%d", rowIdx))).FillWidth().Gap(8).Children(func() {
					for colIdx, it := range items[rowStart:rowEnd] {
						cardItem := it
						card := ui.ButtonBase(c.Key(cardItem.key)).Label(cardItem.label).
							Grow(1).Basis(0).MinWidth(0).Height(cardH).
							Padding(0, 12).Gap(10).Radius(12).AlignItems(ui.Center).
							Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
						reflow.apply(card, cardItem.id, rowIdx, colIdx)
						switch {
						case cardItem.active && p.Nebula:
							card.Background(p.AccentSurface).Border(1.5, p.Accent)
							card.Shadow(0, 4, 14, 0, p.Accent.Alpha(0.14))
						case cardItem.active:
							card.Background(p.SidebarRowSelected).Border(1.5, p.Accent)
						case card.Hovered():
							card.Background(settingsGlassControlBg(p, true)).Border(1.5, p.BorderStrong)
						default:
							card.Background(settingsGlassTint(p, 0.58, 0.52)).Border(1.5, p.Border)
						}

						card.Children(func() {
							// Uniform 30x30 rounded icon tile (matching Agent Providers strip)
							tileBg, tileBd := settingsGlassTint(p, 0.62, 0.44), p.BorderSubtle
							iconCol := p.Text
							if cardItem.active {
								tileBg, tileBd = p.Accent.Alpha(0.12), p.Accent.Alpha(0.30)
								if cardItem.useLayer {
									iconCol = p.Accent
								}
							}
							ui.Box(c).Size(30, 30).Radius(8).Center().Shrink(0).
								Background(tileBg).Border(1, tileBd).Children(func() {
								if cardItem.useLayer {
									ui.Icon(c, kubai.Layers()).FontSize(15).TextColor(iconCol)
								} else {
									runtimeLogoTinted(c, cardItem.logoSlug, 16, iconCol)
								}
							})

							ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
								ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
									txtCol := p.TextMuted
									if cardItem.active || card.Hovered() {
										txtCol = p.Text
									}
									ui.Text(c, cardItem.title).FontSize(13).FontWeight(580).TextColor(txtCol).
										SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									if cardItem.countStr != "" {
										cntCol := p.TextSubtle
										if cardItem.active {
											cntCol = p.Accent
										}
										ui.Text(c, cardItem.countStr).Font(p.CodeFont).FontFeatures("tnum").
											FontSize(11).FontWeight(560).TextColor(cntCol).SingleLine().Shrink(0)
									} else if cardItem.dotColor != nil {
										ui.Box(c).Size(6, 6).Radius(3).Background(*cardItem.dotColor).Shrink(0)
									}
								})
								ui.Text(c, cardItem.sub).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							})
						}).OnClick(cardItem.onClick)
					}
					for pad := rowEnd - rowStart; pad < cols; pad++ {
						ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(cardH).Padding(0, 12).Border(1.5, ui.Transparent)
					}
				})
			}
		})
	})

	// Return selected order index for directional reveal animation
	order := 0
	for i, pItem := range providers {
		if pItem.ID == s.mp.selectedID {
			return i + 3
		}
	}
	switch s.mp.selectedID {
	case modelCatalogID:
		order = 0
	case builtinCodexProviderID:
		order = 1
	case localMagpieCatalogID:
		order = 2
	}
	return order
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

	// 1. Standalone Hero Card (identical silhouette to Agent Providers Hero Card)
	ui.Column(c.Key("mp-codex-hero")).FillWidth().Padding(16, 18).Gap(10).Radius(14).Clip().
		Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
		Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
		ui.Row(c).FillWidth().Gap(14).AlignItems(ui.Center).Wrap().Children(func() {
			tone := ""
			if loggedIn {
				tone = "success"
			}
			s.mpBrandTile(c, p, "openai", 42, tone)

			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, "OpenAI (Codex)").FontSize(16.5).FontWeight(660).TextColor(p.Text).SingleLine()
					if loggedIn && codexAcc.Plan != "" {
						s.mpQuietBadge(c, p, codexAcc.Plan, true, false)
					}
					if loggedIn {
						s.mpStatusDotPill(c, p, "ok", s.tr("Connected"))
					} else {
						s.mpStatusDotPill(c, p, "muted", s.tr("Codex not signed in"))
					}
				})
				sub := s.tr("Sign in with Codex CLI (`codex login`) to enable automatic bridging.")
				if loggedIn {
					switch {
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
	})

	// 2. Sync Configuration Card
	toggleLabel := fmt.Sprintf(s.tr("Sync Codex with %s"), syncedNames)
	s.settingsFlatGroup(c, p, s.tr("Sync configuration"), func() {
		s.settingsFlatRow(c, p,
			toggleLabel,
			s.tr("Reads ~/.codex/auth.json strictly read-only and bridges your Codex login and native Codex models into isolated sessions without mutating host files."),
			false,
			func() {
				nebulaToggleSwitch(c, p, "mp-bridge-codex-pi", toggleLabel, bridgeOn, false, func(next bool) {
					v := next
					s.settingsDraft.BridgeCodexToPi = &v
				})
			},
		)
	})

	// 3. Native Models Card
	s.settingsFlatGroup(c, p, fmt.Sprintf("%s (%d)", s.tr("Models"), len(nativeModels)), func() {
		if len(nativeModels) == 0 {
			nebulaEmptyState(c, p, kubai.Layers(), s.tr("No models available"),
				s.tr("Sign in with Codex CLI (`codex login`) to view and share native Codex models."), "", nil)
			return
		}
		for i, m := range nativeModels {
			row := ui.Row(c.Key("mp-codex-m-"+m.ID)).FillWidth().MinHeight(54).Padding(10, 18).Gap(12).AlignItems(ui.Center)
			if i+1 < len(nativeModels) {
				row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
			}
			row.Children(func() {
				s.mpModelIconTile(c, p, "codex", m.ID)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, m.Name).FontSize(13).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…")
					ui.Text(c, m.ID).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
				})
				ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
					s.mpQuietAgentChip(c, p, "codex")
					if bridgeOn && loggedIn {
						for _, sid := range syncedIDs {
							s.mpQuietAgentChip(c, p, sid)
						}
					}
				})
			})
		}
	})
}

// --- Sticky Save Footer ---

func (s *desktop) settingsModelProvidersFooter(c *ui.Context, p palette, padX, maxW float32) {
	dirty := s.modelProvidersDirty()
	if s.mp.wizardOpen || (!dirty && !s.settingsSaving) {
		return
	}
	ui.Row(c.Key("settings-mp-footer")).FillWidth().Shrink(0).Justify(ui.Center).
		Padding(12, padX).Material(translucentGlassMaterial(p, settingsRailBase(p), 0.56, 0.50)).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().MaxWidth(maxW).MinWidth(0).Gap(10).AlignItems(ui.Center).Children(func() {
			if dirty {
				ui.Box(c).Size(7, 7).Radius(4).Background(p.Warning).Shrink(0)
				ui.Text(c, s.tr("Unsaved changes")).FontSize(12).FontWeight(550).TextColor(p.Warning).Grow(1)
			} else {
				ui.Spacer(c)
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

// --- Unified Kephal Frosted Glass Primitives for Model Providers ---

func (s *desktop) mpAgentLensPill(c *ui.Context, p palette, key, rt, label string, active bool, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(26).Padding(0, 9).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	switch {
	case active:
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.40))
	case btn.Hovered():
		btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
	default:
		btn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
	}
	txtCol := p.TextMuted
	if active {
		txtCol = p.Accent
	} else if btn.Hovered() {
		txtCol = p.Text
	}
	btn.Children(func() {
		if rt == "" {
			ui.Icon(c, kubai.Globe()).FontSize(12).TextColor(txtCol).Shrink(0)
		} else {
			runtimeLogo(c, rt, 13)
		}
		ui.Text(c, label).FontSize(11.5).FontWeight(540).TextColor(txtCol).SingleLine()
	}).OnClick(onClick)
}

func (s *desktop) mpSearchBar(c *ui.Context, p palette, key string, val *string, placeholder string, height float32) {
	if height <= 0 {
		height = 32
	}
	box := ui.Row(c.Key(key+"-box")).FillWidth().Height(height).Padding(0, 9, 0, 10).Gap(7).Radius(9).AlignItems(ui.Center).
		Background(settingsGlassTint(p, 0.54, 0.42)).Border(1, settingsGlassCardBorder(p)).Transition(p.Transition)
	if box.FocusWithin() {
		box.Background(settingsGlassTint(p, 0.78, 0.54)).BorderColor(p.Accent)
	}
	box.Children(func() {
		ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
		ui.TextInputBase(c.Key(key), val).
			Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
			Label(placeholder).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
		if val != nil && *val != "" {
			clr := ui.ButtonBase(c.Key(key+"-clr")).Label(s.tr("Clear search")).
				Size(18, 18).Radius(9).Center().Shrink(0).Cursor(ui.CursorPointer)
			if clr.Hovered() {
				clr.Background(settingsGlassHoverBg(p))
			}
			clr.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted)
			}).OnClick(func() { *val = "" })
		}
	})
}

func (s *desktop) mpGlassTextField(c *ui.Context, p palette, key string, val *string, placeholder string, mono bool, height float32) {
	if height <= 0 {
		height = 34
	}
	box := ui.Row(c.Key(key+"-box")).FillWidth().Height(height).Padding(0, 11).Radius(9).AlignItems(ui.Center).
		Background(settingsGlassControlBg(p, false)).Border(1, p.Border).Transition(p.Transition)
	if box.FocusWithin() {
		box.Background(settingsGlassControlBg(p, true)).BorderColor(p.Accent)
	}
	box.Children(func() {
		in := ui.TextInputBase(c.Key(key), val).
			Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
			Label(placeholder).Grow(1).MinWidth(0).TextColor(p.Text).FocusRing(false)
		if mono {
			in.Font(p.CodeFont).FontSize(12)
		} else {
			in.FontSize(12.5)
		}
	})
}

func (s *desktop) mpBrandTile(c *ui.Context, p palette, brandID string, size float32, tone string) {
	rad := float32(10)
	if size >= 40 {
		rad = 11
	} else if size <= 32 {
		rad = 8
	}
	iconSz := size * 0.52
	bg, bd, fg := settingsGlassTint(p, 0.62, 0.46), p.Border, p.Text
	switch tone {
	case "success":
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.28), p.Success
	case "accent":
		bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.30), p.Accent
	}
	ui.Box(c).Size(size, size).Radius(rad).Center().Shrink(0).
		Background(bg).Border(1, bd).Children(func() {
		runtimeLogoTinted(c, brandID, iconSz, fg)
	})
}

func (s *desktop) mpModelIconTile(c *ui.Context, p palette, rt, modelID string) {
	ui.Box(c).Size(30, 30).Radius(8).Center().Shrink(0).
		Background(settingsGlassTint(p, 0.50, 0.36)).Border(1, p.BorderSubtle).Children(func() {
		modelLogo(c, rt, modelID, 16)
	})
}

func (s *desktop) mpStatusDotPill(c *ui.Context, p palette, state, label string) {
	bg, bd, fg, dot := p.Surface, p.BorderSubtle, p.TextSubtle, p.TextSubtle.Alpha(0.45)
	showDot := false
	switch state {
	case "ok":
		bg, bd, fg, dot, showDot = p.SuccessSurface, p.Success.Alpha(0.26), p.Success, p.Success, true
	case "accent":
		bg, bd, fg, dot, showDot = p.AccentSurface, p.Accent.Alpha(0.28), p.Accent, p.Accent, true
	case "warn":
		bg, bd, fg, dot, showDot = p.WarningSurface, p.Warning.Alpha(0.28), p.Warning, p.Warning, true
	}
	ui.Row(c).Height(20).Padding(0, 8).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
		Background(bg).Border(1, bd).Children(func() {
		if showDot {
			ui.Box(c).Size(6, 6).Radius(3).Background(dot).Shrink(0)
		}
		ui.Text(c, label).FontSize(11).FontWeight(580).TextColor(fg).SingleLine()
	})
}

func (s *desktop) mpQuietBadge(c *ui.Context, p palette, label string, accent, mono bool) {
	bg, bd, fg := settingsGlassTrackBg(p), p.BorderSubtle, p.TextMuted
	if accent {
		bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.28), p.Accent
	}
	ui.Row(c).Height(19).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
		Background(bg).Border(1, bd).Children(func() {
		t := ui.Text(c, label).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
		if mono {
			t.Font(p.CodeFont).FontFeatures("tnum")
		}
	})
}

func (s *desktop) mpQuietAgentChip(c *ui.Context, p palette, rt string) {
	ui.Row(c).Height(22).Padding(0, 7, 0, 5).Gap(5).Radius(6).AlignItems(ui.Center).Shrink(0).
		Background(settingsGlassTint(p, 0.48, 0.36)).Border(1, p.BorderSubtle).Children(func() {
		runtimeLogo(c, rt, 12)
		ui.Text(c, runtimeShortName(rt)).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
	})
}

func (s *desktop) renderAgentSelectChip(c *ui.Context, p palette, key, rt string, cap *domain.CustomProviderCapability, selected, disabled bool, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(runtimeName(rt)).
		Height(30).Padding(0, 10, 0, 8).Gap(6).Radius(8).
		AlignItems(ui.Center).Shrink(0).Disabled(disabled).Transition(p.Transition)
	switch {
	case disabled:
		btn.Opacity(0.38).Cursor(ui.CursorNotAllowed).Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle)
	case selected:
		btn.Cursor(ui.CursorPointer).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
	case btn.Hovered():
		btn.Cursor(ui.CursorPointer).Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
	default:
		btn.Cursor(ui.CursorPointer).Background(settingsGlassTint(p, 0.48, 0.36)).Border(1, p.Border)
	}
	btn.Children(func() {
		runtimeLogo(c, rt, 14)
		col := p.TextMuted
		if selected {
			col = p.Text
		}
		ui.Text(c, runtimeName(rt)).FontSize(12).FontWeight(540).TextColor(col).SingleLine()
		if selected {
			ui.Icon(c, kubai.Check()).FontSize(11.5).TextColor(p.Accent).Shrink(0)
		}
	})
	if !disabled && onClick != nil {
		btn.OnClick(onClick)
	}
	if disabled && cap != nil && len(cap.SupportedAPIs) > 0 {
		overlay.Tooltip(c, btn, fmt.Sprintf(s.tr("Supported protocols: %s"), formatSupportedProtocolList(cap)), overlay.TooltipProps{})
	}
}

func (s *desktop) renderSmallTogglePill(c *ui.Context, p palette, key, label string, active bool, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(24).Padding(0, 9).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if active {
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.42))
	} else if btn.Hovered() {
		btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
	} else {
		btn.Background(settingsGlassTint(p, 0.42, 0.32)).Border(1, p.BorderSubtle)
	}
	btn.Children(func() {
		col := p.TextMuted
		if active {
			col = p.Accent
		}
		ui.Text(c, label).FontSize(11).FontWeight(540).TextColor(col).SingleLine()
	}).OnClick(onClick)
}

// mpModelAgentScopePill renders a compact frosted pill with active agent logos that opens a
// Liquid Glass checklist popover to configure per-model execution agents without cluttering model rows.
func (s *desktop) mpModelAgentScopePill(
	c *ui.Context,
	p palette,
	key string,
	api domain.ProviderAPI,
	parentAgents []string,
	effAgents []string,
	hasOverride bool,
	onToggle func(rt string),
	onReset func(),
) {
	eligible := domain.CustomProviderRuntimes()
	isOpen := s.mp.modelAgentPopOpen && s.mp.modelAgentPopKey == key
	matchesParent := !hasOverride || (len(effAgents) == len(parentAgents) && func() bool {
		for _, a := range parentAgents {
			if !slices.Contains(effAgents, a) {
				return false
			}
		}
		return true
	}())

	var triggerLabel string
	switch {
	case matchesParent:
		triggerLabel = s.tr("Provider default")
	case len(effAgents) == 1:
		triggerLabel = fmt.Sprintf(s.tr("Only %s"), runtimeShortName(effAgents[0]))
	default:
		triggerLabel = fmt.Sprintf("%d/%d", len(effAgents), len(parentAgents))
	}

	btn := ui.ButtonBase(c.Key("mp-scope-btn-"+key)).Label(triggerLabel).
		Height(26).Padding(0, 8).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	switch {
	case isOpen:
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
	case !matchesParent:
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32))
	case btn.Hovered():
		btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
	default:
		btn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
	}

	fg := p.TextMuted
	if isOpen || !matchesParent {
		fg = p.Accent
	}
	btn.Children(func() {
		ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
			maxIcons := min(len(effAgents), 3)
			for i := 0; i < maxIcons; i++ {
				runtimeLogo(c, effAgents[i], 12)
			}
		})
		ui.Text(c, triggerLabel).FontSize(11).FontWeight(540).TextColor(fg).SingleLine()
		ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(fg.Alpha(0.75)).Shrink(0)
	})

	if btn.Clicked() {
		if isOpen {
			s.mp.modelAgentPopOpen = false
		} else {
			s.mp.modelAgentPopKey = key
			s.mp.modelAgentPopOpen = true
		}
	}

	if s.mp.modelAgentPopKey != key {
		return
	}

	ui.PopoverBase(c.Key("mp-scope-pop-"+key), btn, &s.mp.modelAgentPopOpen, func(panel ui.Element) {
		panel.AttachTo(btn, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
		panel.Width(248).Padding(10).Radius(14).Material(liquidPopoverMaterial(p, s.themeWave.active)).
			Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(motion.Popup())

		panel.Children(func() {
			ui.Column(c).FillWidth().Gap(6).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Padding(0, 2, 2, 2).Children(func() {
					ui.Text(c, s.tr("Agent scope")).FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
					ui.Spacer(c)
					if !matchesParent && onReset != nil {
						rst := ui.ButtonBase(c.Key("mp-scope-rst-"+key)).Label(s.tr("Inherit provider default")).
							Height(20).Padding(0, 6).Radius(5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
						if rst.Hovered() {
							rst.Background(settingsGlassHoverBg(p))
						}
						rst.Children(func() {
							ui.Text(c, s.tr("Inherit provider default")).FontSize(10.5).FontWeight(550).TextColor(p.Accent).SingleLine()
						}).OnClick(onReset)
					}
				})

				for _, desc := range eligible {
					rtID := desc.ID
					allowed := slices.Contains(parentAgents, rtID) && domain.ProviderAPISupportsRuntime(api, rtID)
					checked := allowed && slices.Contains(effAgents, rtID)
					row := ui.ButtonBase(c.Key("mp-scope-opt-"+key+"-"+rtID)).Label(runtimeName(rtID)).
						FillWidth().Height(30).Padding(0, 8).Gap(8).Radius(8).
						AlignItems(ui.Center).Justify(ui.Start).Disabled(!allowed)
					if !allowed {
						row.Opacity(0.42).Cursor(ui.CursorNotAllowed)
					} else {
						row.Cursor(ui.CursorPointer)
						styleGlassOptionRow(row, p, checked, row.Hovered())
					}
					row.Children(func() {
						nebulaCheckbox(c, p, checked)
						runtimeLogo(c, rtID, 14)
						ui.Text(c, runtimeName(rtID)).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
					}).OnClick(func() {
						if allowed && onToggle != nil {
							onToggle(rtID)
						}
					})
				}
			})
		})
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
	s.mp.localScope = 0
	s.mp.providerModels = ui.ListState{}
	s.mp.catalogList = ui.ListState{}
	s.mp.manualAddOpen = false
	s.mp.editingModelIdx = 0
	s.mp.newModelID = ""
	s.mp.newModelName = ""
	s.mp.newModelCtx = ""
	s.mp.newModelMaxTok = ""
	s.mp.newModelAgents = nil
	s.mp.modelAgentPopOpen = false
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
	removed := list[idx]
	if domain.NormalizeProviderAPI(removed.API) == domain.ProviderAPIMagpie &&
		strings.EqualFold(domain.MagpieBaseRootURL(removed.BaseURL), s.defaultMagpieBaseURL()) {
		off := false
		s.settingsDraft.AutoSyncLocalMagpie = &off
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
