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
	agentModelsPrefix       = "__agent__:"
	builtinCodexProviderID  = "__builtin_codex__"
	builtinClaudeProviderID = "__builtin_claude__"
	builtinAGYProviderID    = "__builtin_agy__"
	builtinDimProviderID    = "__builtin_dim__"
	// Legacy alias redirected to agentModelsID("codex") — no cross-agent mixed overview.
	modelCatalogID = "__model_catalog__"
)

func agentModelsID(rt string) string {
	return agentModelsPrefix + strings.ToLower(strings.TrimSpace(rt))
}

func parseAgentModelsID(sel string) (string, bool) {
	if !strings.HasPrefix(sel, agentModelsPrefix) {
		return "", false
	}
	rt := strings.TrimPrefix(sel, agentModelsPrefix)
	if rt == "" {
		return "", false
	}
	return rt, true
}

func exclusiveLoginProviderID(rt string) string {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "claude":
		return builtinClaudeProviderID
	case "agy":
		return builtinAGYProviderID
	case "dim":
		return builtinDimProviderID
	default:
		return ""
	}
}

func parseExclusiveLoginProviderID(sel string) (string, bool) {
	switch sel {
	case builtinClaudeProviderID:
		return "claude", true
	case builtinAGYProviderID:
		return "agy", true
	case builtinDimProviderID:
		return "dim", true
	default:
		return "", false
	}
}

type modelProvidersUIState struct {
	selectedID      string
	presetPicker    bool // legacy alias kept in sync with wizardOpen for tests
	wizardOpen      bool
	wizardStep      int // 1 = Choose source / custom, 2 = Connect & test, 3 = Select model cards
	wizDraft        domain.CustomModelProvider
	wizPresetSearch string
	wizPresetCat    string // "" | "cloud" | "anthropic" | "local"
	wizShowKey      bool
	wizTestResult   *app.TestProviderConnectionResult
	wizFetching     bool
	wizFetchID      uint64
	wizFetchErr     string
	wizModelFilter  string
	wizModelScope   string // "" | "groups"
	wizCapFilter    string // "" | "reasoning" | "vision" | "tools" | "longctx" | "fast"
	wizModelList    ui.ListState
	wizHeadersOpen  bool
	wizNewHdrKey    string
	wizNewHdrVal    string
	wizManualOpen   bool
	wizNewModelID   string
	wizNewModelName string

	configOpen     bool // Collapsible connection & protocol settings drawer on configured provider detail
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
	newModelTools  bool
	newModelAgents []string
	fetching       bool
	fetchErr       string
	fetched        []domain.CustomModelEntry
	fetchFilter    string
	fetchedList    ui.ListState
	providerModels ui.ListState
	codexHostAuth  *agent.AccountInfo

	agentFilter      string
	providerSearch   string
	modelFilter      string
	modelScope       string // "" | "enabled" | "groups"
	capFilter        string // "" | "reasoning" | "vision" | "tools" | "longctx" | "fast"
	codexModelQuery      string
	codexCapFilter       string
	codexList            ui.ListState
	loginModelQuery      string
	loginCapFilter       string
	loginList            ui.ListState
	manualAddOpen        bool
	editingModelIdx      int // 1-based index of expanded model capability editor; 0 = none
	editingModelKey      string
	editModelCtx         string
	editModelMaxTok      string
	agentOwnershipFilter string // "" | "independent" | "shared"
	catalogAgent         string
	catalogQuery         string
	catalogCapFilter     string
	catalogList          ui.ListState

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
	if !s.isLoginAccountConnected("codex") {
		return nil
	}
	if s.probes != nil {
		if native := agent.FilterNativeCodexModels(s.probes["codex"].Models); len(native) > 0 {
			return native
		}
	}
	return agent.FallbackCodexModelsForPi()
}

func codexSyncedRuntimeIDs() []string {
	return domain.CodexSyncRuntimeIDs()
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

// Tab 10: Model Providers — Split-pane Provider Workbench (left provider list + right model card canvas)
// with graceful narrow collapse, full arbitrary provider support, and rich per-model capability cards.
func (s *desktop) settingsModelProvidersPage(c *ui.Context, p palette, narrow bool) {
	s.ensureSettingsInit()
	if s.mp.presetPicker && !s.mp.wizardOpen {
		s.openAddProviderWizard()
	}

	s.settingsPageHeader(c, p,
		s.tr("Model Providers"),
		s.tr("Connect any custom or preset model provider, inspect model capabilities on cards, and route models across compatible agents."),
		func() {
			if s.mp.wizardOpen {
				settingsGlassButton(c, p, "mp-close-wizard-top", s.tr("Close"), kubai.X(), true, false, false, func() {
					s.closeAddProviderWizard()
				})
				return
			}
			ui.Row(c).Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
				settingsGlassButton(c, p, "mp-refresh-catalog", s.tr("Refresh models"), kubai.RefreshCw(), true, s.probing, !s.connected, func() {
					s.probeWith(true)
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

	renderDetail := func(selectedOrder int, detailNarrow bool) {
		reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
		subProg, subDir, _ := s.settingsSubAnim.eval(c, "mp:"+s.mp.selectedID, selectedOrder, settingsSubRevealDur, reduceMotion, s.themeWave.active)
		detailWrap := ui.Column(c.Key("mp-detail-" + s.mp.selectedID)).FillWidth().Gap(10)
		if !detailNarrow {
			detailWrap.Grow(1).FillHeight().MinHeight(0)
		}
		if subProg < 0.999 {
			detailWrap.Translate((1-subProg)*12*subDir, 0).Opacity(0.20 + 0.80*subProg)
		}
		detailWrap.Children(func() {
			if loginRT, isExclusiveLogin := parseExclusiveLoginProviderID(s.mp.selectedID); isExclusiveLogin {
				s.settingsExclusiveLoginProviderDetail(c, p, loginRT, detailNarrow)
				return
			}
			switch s.mp.selectedID {
			case builtinCodexProviderID:
				s.settingsBuiltinCodexDetail(c, p, detailNarrow)
			default:
				if selectedIdx >= 0 && selectedIdx < len(providers) {
					s.settingsProviderDetailEditor(c, p, selectedIdx, detailNarrow)
				} else {
					s.settingsModelProvidersEmptyWelcome(c, p)
				}
			}
		})
	}

	if narrow {
		selectedOrder := s.settingsProviderStrip(c, p, providers, selectedIdx, true)
		renderDetail(selectedOrder, true)
		return
	}

	// Desktop Full-Height Left-Right Split Workbench (zero nested scrollbars or 540px clipping)
	ui.Row(c.Key("mp-split-workbench")).FillWidth().Grow(1).MinHeight(0).Gap(14).AlignItems(ui.Stretch).Children(func() {
		selectedOrder := s.settingsProviderSidebar(c, p, providers, selectedIdx)
		ui.Column(c.Key("mp-right-pane")).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(func() {
			renderDetail(selectedOrder, false)
		})
	})
}

// --- Desktop Left Provider Sidebar (Merged Cindy-style: Connected Logins + Custom Providers) ---

func (s *desktop) settingsProviderSidebar(c *ui.Context, p palette, providers []domain.CustomModelProvider, selectedIdx int) int {
	codexAcc := s.resolvedCodexHostAccount()
	nativeCodexCount := len(s.detectedNativeCodexModels())
	searchQ := strings.ToLower(strings.TrimSpace(s.mp.providerSearch))

	ui.Column(c.Key("mp-provider-sidebar")).Width(224).Shrink(0).FillHeight().MinHeight(0).Radius(13).Clip().
		Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
		Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {

		// Top Search Box
		ui.Box(c).FillWidth().Shrink(0).Padding(10, 10, 9, 10).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			s.mpSearchBar(c, p, "mp-rail-search", &s.mp.providerSearch, s.tr("Search providers…"), 30)
		})

		// Independently scrollable Provider List (Zero duplication, zero unlogged-in accounts)
		ui.Scroll(c.Key("mp-sidebar-scroll")).Grow(1).MinHeight(0).FillWidth().Children(func() {
			ui.Column(c).FillWidth().Padding(8, 8, 10, 8).Gap(12).Children(func() {
				renderRow := func(item mpStripCardItem) {
					row := ui.ButtonBase(c.Key(item.key)).Label(item.label).
						FillWidth().Height(46).Padding(0, 9).Gap(9).Radius(9).
						AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
					switch {
					case item.active && p.Nebula:
						row.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.55))
					case item.active:
						row.Background(p.SidebarRowSelected).Border(1, p.Accent.Alpha(0.55))
					case row.Hovered():
						row.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					default:
						row.Background(ui.Transparent).Border(1, ui.Transparent)
					}
					row.Children(func() {
						tone := ""
						if item.active {
							tone = "accent"
						}
						s.mpBrandTileNamed(c, p, item.logoSlug, item.title, 26, tone)

						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
								txtCol := p.TextMuted
								if item.active || row.Hovered() {
									txtCol = p.Text
								}
								fw := 550
								if item.active {
									fw = 620
								}
								ui.Text(c, item.title).FontSize(12.5).FontWeight(fw).TextColor(txtCol).
									SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if item.countStr != "" {
									cntCol := p.TextSubtle
									if item.active {
										cntCol = p.Accent
									}
									ui.Text(c, item.countStr).Font(p.CodeFont).FontFeatures("tnum").
										FontSize(11).FontWeight(580).TextColor(cntCol).SingleLine().Shrink(0)
								} else if item.dotColor != nil {
									ui.Box(c).Size(6, 6).Radius(3).Background(*item.dotColor).Shrink(0)
								}
							})
							ui.Text(c, item.sub).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
					}).OnClick(item.onClick)
				}

				// === Group 1: Connected Subscriptions & Account Logins (ONLY logged-in accounts!) ===
				type loginProviderEntry struct {
					rtID     string
					targetID string
					title    string
					logoSlug string
					keywords string
				}
				allLoginCandidates := []loginProviderEntry{
					{rtID: "codex", targetID: builtinCodexProviderID, title: "OpenAI (Codex)", logoSlug: "openai", keywords: "openai codex chatgpt oauth subscription"},
					{rtID: "claude", targetID: builtinClaudeProviderID, title: "Claude Code", logoSlug: "claude", keywords: "claude code oauth anthropic subscription"},
					{rtID: "agy", targetID: builtinAGYProviderID, title: "AGY", logoSlug: "agy", keywords: "agy google antigravity gemini login"},
					{rtID: "dim", targetID: builtinDimProviderID, title: "DimAgent", logoSlug: "dim", keywords: "dim dimagent native login"},
				}

				var visibleLogins []loginProviderEntry
				for _, le := range allLoginCandidates {
					if !s.isLoginAccountConnected(le.rtID) {
						continue
					}
					if searchQ == "" ||
						strings.Contains(strings.ToLower(le.title), searchQ) ||
						strings.Contains(le.keywords, searchQ) {
						visibleLogins = append(visibleLogins, le)
					}
				}
				if len(visibleLogins) > 0 {
					ui.Column(c).FillWidth().Gap(3).Children(func() {
						ui.Text(c, s.tr("Subscriptions & logins")).FontSize(11).FontWeight(620).
							TextColor(p.TextSubtle).Padding(2, 6, 3, 6).SingleLine()

						for _, le := range visibleLogins {
							item := le
							dot := p.Success
							var sub string
							var modelCnt int
							if item.rtID == "codex" {
								modelCnt = nativeCodexCount
								sub = s.formatLoginAccountSidebarSub("codex", codexAcc, modelCnt)
							} else {
								modelCnt = len(s.detectedExclusiveLoginModels(item.rtID))
								acc := s.resolvedExclusiveLoginAccount(item.rtID)
								sub = s.formatLoginAccountSidebarSub(item.rtID, acc, modelCnt)
							}
							renderRow(mpStripCardItem{
								id:       item.targetID,
								key:      "mp-rail-login-" + item.rtID,
								label:    item.title,
								title:    item.title,
								sub:      sub,
								logoSlug: item.logoSlug,
								dotColor: &dot,
								active:   s.mp.selectedID == item.targetID,
								onClick:  func() { s.selectModelProvider(item.targetID) },
							})
						}
					})
				}

				// === Group 2: Custom Providers (API Keys, Relays, Local Runtimes & Gateways) ===
				var filteredProvs []int
				for i := range providers {
					prov := providers[i]
					if searchQ != "" &&
						!strings.Contains(strings.ToLower(prov.Name), searchQ) &&
						!strings.Contains(strings.ToLower(prov.ID), searchQ) &&
						!strings.Contains(strings.ToLower(prov.BaseURL), searchQ) {
						continue
					}
					filteredProvs = append(filteredProvs, i)
				}

				if len(filteredProvs) > 0 || (len(providers) == 0 && searchQ == "") {
					ui.Column(c).FillWidth().Gap(3).Children(func() {
						ui.Row(c).FillWidth().Padding(2, 6, 3, 6).AlignItems(ui.Center).Gap(5).Children(func() {
							hdr := s.tr("Custom providers")
							if len(providers) > 0 {
								hdr = fmt.Sprintf("%s (%d)", hdr, len(providers))
							}
							ui.Text(c, hdr).FontSize(11).FontWeight(620).TextColor(p.TextSubtle).SingleLine().Grow(1).MinWidth(0)
							miniAdd := ui.ButtonBase(c.Key("mp-rail-quick-add")).Label(s.tr("Add provider")).
								Size(21, 21).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
							if miniAdd.Hovered() {
								miniAdd.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35))
							} else {
								miniAdd.Border(1, ui.Transparent)
							}
							miniAdd.Children(func() {
								icCol := p.IconMuted
								if miniAdd.Hovered() {
									icCol = p.Accent
								}
								ui.Icon(c, kubai.Plus()).FontSize(12).TextColor(icCol)
							}).OnClick(s.openAddProviderWizard)
							overlay.Tooltip(c, miniAdd, s.tr("Add provider"), overlay.TooltipProps{})
						})

						if len(providers) == 0 && searchQ == "" {
							emptyBtn := ui.ButtonBase(c.Key("mp-rail-empty-add")).Label(s.tr("Add any provider")).
								FillWidth().Padding(12, 10).Gap(5).Radius(10).Column().AlignItems(ui.Center).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							if emptyBtn.Hovered() {
								emptyBtn.Background(p.AccentSurface.Alpha(0.45)).Border(1, p.Accent.Alpha(0.45))
							} else {
								emptyBtn.Background(settingsGlassTint(p, 0.32, 0.24)).Border(1, p.BorderSubtle)
							}
							emptyBtn.Children(func() {
								ui.Box(c).Size(26, 26).Radius(7).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
									ui.Icon(c, kubai.Plus()).FontSize(13).TextColor(p.Accent)
								})
								ui.Text(c, s.tr("Add any provider")).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()
								ui.Text(c, s.tr("OpenAI, Anthropic, Gemini, relays, Ollama, Magpie…")).
									FontSize(10.5).LineHeight(1.38).TextColor(p.TextSubtle).TextAlign(ui.Center)
							}).OnClick(s.openAddProviderWizard)
						} else {
							for _, idx := range filteredProvs {
								prov := providers[idx]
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
								renderRow(mpStripCardItem{
									id:       provID,
									key:      "mp-rail-" + provID,
									label:    prov.Name,
									title:    prov.Name,
									sub:      sub,
									logoSlug: provID,
									dotColor: &dot,
									active:   idx == selectedIdx && s.mp.selectedID == provID,
									onClick:  func() { s.selectModelProvider(provID) },
								})
							}
						}
					})
				}

				if len(visibleLogins) == 0 && len(filteredProvs) == 0 && searchQ != "" {
					ui.Row(c.Key("mp-sidebar-empty")).FillWidth().Padding(12, 6).Justify(ui.Center).Children(func() {
						ui.Text(c, s.tr("No matching providers")).FontSize(11.5).TextColor(p.TextSubtle)
					})
				}
			})
		})

		// Pinned Bottom Add Provider CTA when user already has providers
		if len(providers) > 0 {
			ui.Box(c).FillWidth().Shrink(0).Padding(8, 9, 9, 9).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
				addBtn := ui.ButtonBase(c.Key("mp-sidebar-add-btn")).Label(s.tr("Add provider")).
					FillWidth().Height(32).Gap(5).Radius(8).AlignItems(ui.Center).Justify(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if addBtn.Hovered() {
					addBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.42))
				} else {
					addBtn.Background(settingsGlassControlBg(p, false)).Border(1, p.Border)
				}
				addBtn.Children(func() {
					fg := p.Text
					if addBtn.Hovered() {
						fg = p.Accent
					}
					ui.Icon(c, kubai.Plus()).FontSize(13).TextColor(fg).Shrink(0)
					ui.Text(c, s.tr("Add provider")).FontSize(12).FontWeight(560).TextColor(fg).SingleLine()
				}).OnClick(s.openAddProviderWizard)
			})
		}
	})

	return s.providerSelectedOrder(providers)
}

func (s *desktop) providerSelectedOrder(providers []domain.CustomModelProvider) int {
	switch s.mp.selectedID {
	case builtinCodexProviderID:
		return 0
	case builtinClaudeProviderID:
		return 1
	case builtinAGYProviderID:
		return 2
	case builtinDimProviderID:
		return 3
	}
	for i, pItem := range providers {
		if pItem.ID == s.mp.selectedID {
			return 4 + i
		}
	}
	return 0
}

// --- Narrow / Compact Horizontal Provider Card Strip (keeps animated grid reflow continuity) ---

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

	agentFilter := strings.ToLower(strings.TrimSpace(s.mp.agentFilter))
	searchQ := strings.ToLower(strings.TrimSpace(s.mp.providerSearch))
	reduceMotion := s.reduceMotion(c)

	stripWrap := ui.Column(c.Key("mp-provider-strip-wrap")).FillWidth().Gap(10)
	stripWrap.Children(func() {
		ui.Row(c.Key("mp-strip-toolbar")).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
			ui.Text(c, s.tr("Providers")).FontSize(12).FontWeight(620).TextColor(p.TextSubtle).Padding(0, 4, 0, 2).SingleLine()
			ui.Box(c).Size(3, 3).Radius(2).Background(p.BorderStrong).Shrink(0)
			ui.Text(c, s.tr("Agent filter")).FontSize(11.5).FontWeight(540).TextColor(p.TextSubtle).SingleLine()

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

		var items []mpStripCardItem

		// 1. Connected Subscriptions & Logins (only genuinely logged-in accounts)
		if codexLoggedIn &&
			(agentFilter == "" || agentFilter == "codex" || (bridgeOn && slices.Contains(syncedIDs, agentFilter))) &&
			(searchQ == "" || strings.Contains("openai codex", searchQ)) {
			dot := p.Success
			sub := s.formatLoginAccountSidebarSub("codex", codexAcc, nativeCodexCount)
			items = append(items, mpStripCardItem{
				id:       builtinCodexProviderID,
				key:      "mp-rail-login-codex",
				label:    "OpenAI (Codex)",
				title:    "OpenAI (Codex)",
				sub:      sub,
				logoSlug: "openai",
				dotColor: &dot,
				active:   s.mp.selectedID == builtinCodexProviderID,
				onClick:  func() { s.selectModelProvider(builtinCodexProviderID) },
			})
		}

		for _, ex := range []struct {
			rtID     string
			targetID string
			title    string
		}{
			{"claude", builtinClaudeProviderID, "Claude Code"},
			{"agy", builtinAGYProviderID, "AGY"},
			{"dim", builtinDimProviderID, "DimAgent"},
		} {
			item := ex
			if !s.isLoginAccountConnected(item.rtID) {
				continue
			}
			if agentFilter != "" && agentFilter != item.rtID {
				continue
			}
			if searchQ != "" && !strings.Contains(strings.ToLower(item.title), searchQ) {
				continue
			}
			models := s.detectedExclusiveLoginModels(item.rtID)
			dot := p.Success
			acc := s.resolvedExclusiveLoginAccount(item.rtID)
			sub := s.formatLoginAccountSidebarSub(item.rtID, acc, len(models))
			items = append(items, mpStripCardItem{
				id:       item.targetID,
				key:      "mp-rail-login-" + item.rtID,
				label:    item.title,
				title:    item.title,
				sub:      sub,
				logoSlug: item.rtID,
				dotColor: &dot,
				active:   s.mp.selectedID == item.targetID,
				onClick:  func() { s.selectModelProvider(item.targetID) },
			})
		}

		// 2. Configured Custom Providers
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
				active:   idx == selectedIdx && s.mp.selectedID == provID,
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
							if cardItem.useLayer {
								tileBg, tileBd, iconCol := settingsGlassTint(p, 0.62, 0.44), p.BorderSubtle, p.Text
								if cardItem.active {
									tileBg, tileBd, iconCol = p.Accent.Alpha(0.12), p.Accent.Alpha(0.30), p.Accent
								}
								ui.Box(c).Size(30, 30).Radius(8).Center().Shrink(0).
									Background(tileBg).Border(1, tileBd).Children(func() {
									ui.Icon(c, kubai.Layers()).FontSize(15).TextColor(iconCol)
								})
							} else {
								tone := ""
								if cardItem.active {
									tone = "accent"
								}
								s.mpBrandTileNamed(c, p, cardItem.logoSlug, cardItem.title, 30, tone)
							}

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

	return s.providerSelectedOrder(providers)
}

// --- Built-in OpenAI (Codex) Source Detail Panel (Model Cards) ---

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

	q := strings.ToLower(strings.TrimSpace(s.mp.codexModelQuery))
	hasSpeed := false
	visible := make([]domain.ModelInfo, 0, len(nativeModels))
	for _, m := range nativeModels {
		caps := m.ResolveCapabilities("codex")
		if caps.HasFastTier || caps.HasUltrafast {
			hasSpeed = true
		}
		if q != "" && !strings.Contains(strings.ToLower(m.ID), q) && !strings.Contains(strings.ToLower(m.Name), q) {
			continue
		}
		if !mpCapabilityMatchesFilter(caps, s.mp.codexCapFilter) {
			continue
		}
		visible = append(visible, m)
	}

	renderCodexHeader := func() {
		ui.Column(c).FillWidth().Gap(10).Padding(0, 0, 10, 0).Children(func() {
			// 1. Compact Hero + Integrated Sync Toggle Card
			toggleLabel := fmt.Sprintf(s.tr("Sync Codex with %s"), syncedNames)
			ui.Column(c.Key("mp-codex-hero")).FillWidth().Radius(13).Clip().
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
				Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
				ui.Row(c).FillWidth().Padding(12, 15).Gap(12).AlignItems(ui.Center).Wrap().Children(func() {
					tone := ""
					if loggedIn {
						tone = "success"
					}
					s.mpBrandTileNamed(c, p, "openai", "OpenAI (Codex)", 36, tone)

					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
							ui.Text(c, "OpenAI (Codex)").FontSize(15).FontWeight(660).TextColor(p.Text).SingleLine()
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
							case codexAcc.Email != "" && strings.TrimSpace(codexAcc.Workspace) != "" && !strings.EqualFold(codexAcc.Email, codexAcc.Workspace):
								sub = fmt.Sprintf("%s · %s", codexAcc.Email, codexAcc.Workspace)
							case codexAcc.Email != "":
								sub = codexAcc.Email
							case strings.EqualFold(codexAcc.AuthMethod, "api_key"):
								sub = s.tr("Codex API Key detected")
							default:
								sub = s.tr("Codex ChatGPT OAuth detected")
							}
						}
						ui.Text(c, sub).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
					})

					codexAvail := s.probes != nil && s.probes["codex"].Available
					s.renderNativeOAuthActionButtons(c, p, "mp-codex-oauth", "codex", loggedIn, codexAvail)
				})

				// Live native OAuth login/logout banner if active
				s.renderNativeOAuthJobBanner(c, p, "mp-codex-oauth-banner", "codex")

				// Integrated Sync Footer Strip
				ui.Row(c).FillWidth().Padding(10, 15).Gap(12).AlignItems(ui.Center).
					Background(settingsGlassTint(p, 0.28, 0.24)).
					BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Text(c, toggleLabel).FontSize(12.5).FontWeight(580).TextColor(p.Text)
						ui.Text(c, s.tr("Reads ~/.codex/auth.json strictly read-only and shares Codex models with every runtime supporting the OpenAI Responses API without mutating host files.")).
							FontSize(11).LineHeight(1.38).TextColor(p.TextMuted)
					})
					nebulaToggleSwitch(c, p, "mp-bridge-codex-pi", toggleLabel, bridgeOn, false, func(next bool) {
						v := next
						s.settingsDraft.BridgeCodexToPi = &v
					})
				})
			})

			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Padding(0, 2).Children(func() {
				ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Models"), len(visible))).
					FontSize(12.5).FontWeight(620).TextColor(p.TextSubtle).SingleLine()
				ui.Spacer(c)
				if len(nativeModels) >= 4 || q != "" {
					ui.Box(c).Width(200).Shrink(0).Children(func() {
						s.mpSearchBar(c, p, "mp-codex-search", &s.mp.codexModelQuery, s.tr("Search models…"), 30)
					})
				}
			})

			if len(nativeModels) > 0 {
				s.mpCapabilityFilterBar(c, p, "mp-codex", &s.mp.codexCapFilter, hasSpeed)
			}
			if len(nativeModels) == 0 {
				s.settingsFlatGroup(c, p, "", func() {
					nebulaEmptyState(c, p, kubai.Layers(), s.tr("No models available"),
						s.tr("Sign in with Codex CLI (`codex login`) to view and share native Codex models."), "", nil)
				})
			} else if len(visible) == 0 {
				s.settingsFlatGroup(c, p, "", func() {
					nebulaEmptyState(c, p, kubai.Search(), s.tr("No matching models"), "", "", nil)
				})
			}
		})
	}

	cols := 2
	if narrow {
		cols = 1
	}
	renderCodexRow := func(rowIdx int) {
		start := rowIdx * cols
		end := min(start+cols, len(visible))
		ui.Box(c.Key(fmt.Sprintf("mp-codex-grid-r-%d", rowIdx))).FillWidth().Padding(0, 0, 10, 0).Children(func() {
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
				for _, mItem := range visible[start:end] {
					m := mItem
					caps := m.ResolveCapabilities("codex")
					s.mpModelCard(c, p, mpModelCardOpts{
						Key:         "mp-codex-card-" + m.ID,
						LogoRuntime: "codex",
						LogoModelID: m.ID,
						Name:        m.Name,
						ModelID:     m.ID,
						Caps:        caps,
						TopRight: func() {
							if m.IsDefault {
								s.mpQuietBadge(c, p, s.tr("Default"), true, false)
							}
						},
						FooterLeft: func() {
							s.mpQuietAgentChip(c, p, "codex")
							if bridgeOn && loggedIn {
								for _, sid := range syncedIDs {
									s.mpQuietAgentChip(c, p, sid)
								}
							}
						},
					})
				}
				for pad := end - start; pad < cols; pad++ {
					mpModelCardGridPlaceholder(c)
				}
			})
		})
	}

	rowCount := (len(visible) + cols - 1) / cols
	if narrow {
		renderCodexHeader()
		for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
			renderCodexRow(rowIdx)
		}
		return
	}

	totalItems := 1 + rowCount
	s.mp.codexList.Key = func(i int) any {
		if i == 0 {
			return "__codex_hdr__"
		}
		start := (i - 1) * cols
		if start < len(visible) {
			return visible[start].ID
		}
		return i
	}
	ui.List(c.Key("mp-codex-list"), &s.mp.codexList, totalItems, func(i int) {
		if i == 0 {
			renderCodexHeader()
			return
		}
		renderCodexRow(i - 1)
	}).FillWidth().Grow(1).MinHeight(0)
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
	s.mpBrandTileNamed(c, p, brandID, brandID, size, tone)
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

func (s *desktop) renderSmallIconTogglePill(c *ui.Context, p palette, key, label string, icon *ui.SVG, active bool, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(25).Padding(0, 9).Gap(4.5).Radius(7).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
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
		if icon != nil {
			ui.Icon(c, icon).FontSize(11).TextColor(col).Shrink(0)
		}
		ui.Text(c, label).FontSize(11).FontWeight(540).TextColor(col).SingleLine()
	}).OnClick(onClick)
}

// mpModelAgentScopePill renders a compact frosted pill with active agent logos that opens a
// Liquid Glass checklist popover to configure per-model execution agents cleanly on each card.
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
		Height(24).Padding(0, 7).Gap(4.5).Radius(7).AlignItems(ui.Center).Shrink(0).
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
			maxIcons := min(len(effAgents), 4)
			for i := 0; i < maxIcons; i++ {
				runtimeLogo(c, effAgents[i], 11.5)
			}
		})
		ui.Text(c, triggerLabel).FontSize(10.5).FontWeight(540).TextColor(fg).SingleLine()
		ui.Icon(c, kubai.ChevronDown()).FontSize(10).TextColor(fg.Alpha(0.75)).Shrink(0)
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
		panel.AttachTo(btn, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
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

func (s *desktop) firstConnectedLoginProviderID() string {
	for _, entry := range []struct {
		rt string
		id string
	}{
		{"codex", builtinCodexProviderID},
		{"claude", builtinClaudeProviderID},
		{"agy", builtinAGYProviderID},
		{"dim", builtinDimProviderID},
	} {
		if s.isLoginAccountConnected(entry.rt) {
			return entry.id
		}
	}
	return ""
}

func (s *desktop) ensureSelectedModelProvider(providers []domain.CustomModelProvider) int {
	if s.mp.selectedID == modelCatalogID {
		s.mp.selectedID = ""
	}
	if _, isAgent := parseAgentModelsID(s.mp.selectedID); isAgent {
		s.mp.selectedID = ""
	}
	if loginRT, isExLogin := parseExclusiveLoginProviderID(s.mp.selectedID); isExLogin {
		if s.isLoginAccountConnected(loginRT) {
			return -1
		}
		s.mp.selectedID = ""
	}
	if s.mp.selectedID == builtinCodexProviderID {
		if s.isLoginAccountConnected("codex") {
			return -1
		}
		s.mp.selectedID = ""
	}
	for i, p := range providers {
		if p.ID == s.mp.selectedID {
			return i
		}
	}
	if firstLogin := s.firstConnectedLoginProviderID(); firstLogin != "" {
		s.mp.selectedID = firstLogin
		return -1
	}
	if len(providers) > 0 {
		s.mp.selectedID = providers[0].ID
		return 0
	}
	s.mp.selectedID = ""
	return -1
}

func (s *desktop) selectModelProvider(id string) {
	if id == modelCatalogID {
		id = s.firstConnectedLoginProviderID()
	}
	if s.mp.selectedID == id {
		return
	}
	s.mp.selectedID = id
	s.mp.configOpen = false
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
	s.mp.capFilter = ""
	s.mp.codexModelQuery = ""
	s.mp.codexCapFilter = ""
	s.mp.loginModelQuery = ""
	s.mp.loginCapFilter = ""
	s.mp.agentOwnershipFilter = ""
	s.mp.catalogQuery = ""
	s.mp.catalogCapFilter = ""
	s.mp.providerModels = ui.ListState{}
	s.mp.catalogList = ui.ListState{}
	s.mp.codexList = ui.ListState{}
	s.mp.loginList = ui.ListState{}
	s.mp.manualAddOpen = false
	s.mp.editingModelIdx = 0
	s.mp.editingModelKey = ""
	s.mp.newModelID = ""
	s.mp.newModelName = ""
	s.mp.newModelCtx = ""
	s.mp.newModelMaxTok = ""
	s.mp.newModelReason = false
	s.mp.newModelVision = false
	s.mp.newModelTools = true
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
	s.mp.configOpen = true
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
		s.selectModelProvider(s.firstConnectedLoginProviderID())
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
	tools := s.mp.newModelTools
	entry := domain.CustomModelEntry{
		ID:            mid,
		Name:          name,
		Enabled:       true,
		Reasoning:     s.mp.newModelReason,
		ContextWindow: ctxWin,
		MaxTokens:     maxTok,
		InputImages:   s.mp.newModelVision,
		ToolCalling:   &tools,
		Agents:        domain.NormalizeCustomModelAgents(prov.API, s.mp.newModelAgents),
	}
	prov.Models = append(prov.Models, entry.Clone(prov.API))
	s.mp.newModelID = ""
	s.mp.newModelName = ""
	s.mp.newModelCtx = ""
	s.mp.newModelMaxTok = ""
	s.mp.newModelReason = false
	s.mp.newModelVision = false
	s.mp.newModelTools = true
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
