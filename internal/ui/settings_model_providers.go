package ui

import (
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/egoist/mygo/style"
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

// mpVirtualListState tracks persistent scroll state and active list element hooks
// (Bounds / ScrollTo) for virtualized ui.List surfaces in Model Providers.
type mpVirtualListState struct {
	scroll   *ui.ScrollState
	boundsFn func() ui.Rect
	scrollTo func(i int, align style.Alignment, a ...ui.Animation)
}

func (l *mpVirtualListState) ensureScroll() *ui.ScrollState {
	if l.scroll == nil {
		l.scroll = ui.NewScrollState()
	}
	return l.scroll
}

func (l *mpVirtualListState) reset() {
	if l.scroll != nil {
		l.scroll.ScrollTo(0, 0)
	}
	l.boundsFn = nil
	l.scrollTo = nil
}

func (l *mpVirtualListState) Bounds() ui.Rect {
	if l != nil && l.boundsFn != nil {
		return l.boundsFn()
	}
	return ui.Rect{}
}

func (l *mpVirtualListState) ScrollTo(i int, align style.Alignment, a ...ui.Animation) {
	if l != nil && l.scrollTo != nil {
		l.scrollTo(i, align, a...)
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
	wizModelList    mpVirtualListState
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
	fetchedShowAll bool
	fetchedList    mpVirtualListState
	providerModels mpVirtualListState
	codexHostAuth  *agent.AccountInfo

	agentFilter          string
	providerSearch       string
	modelFilter          string
	modelScope           string // "" | "enabled" | "groups"
	capFilter            string // "" | "reasoning" | "vision" | "tools" | "longctx" | "fast"
	codexModelQuery      string
	codexCapFilter       string
	codexList            mpVirtualListState
	loginModelQuery      string
	loginCapFilter       string
	loginList            mpVirtualListState
	manualAddOpen        bool
	editingModelIdx      int // 1-based index of expanded model capability editor; 0 = none
	editingModelKey      string
	editModelCtx         string
	editModelMaxTok      string
	agentOwnershipFilter string // "" | "independent" | "shared"
	catalogAgent         string
	catalogQuery         string
	catalogCapFilter     string
	catalogList          mpVirtualListState

	modelAgentPopKey  string
	modelAgentPopOpen bool

	magpieStatus         *app.MagpieStatus
	magpieProviderStatus map[string]app.MagpieStatus
	magpieDetecting      bool
	magpieProbed         bool
	magpieSyncing        bool

	oauthStatus     map[string]app.ProviderOAuthStatus
	oauthPolling    bool
	oauthStarting   map[string]bool
	oauthLoggingOut map[string]bool
	openURLFn       func(string) // optional test hook; defaults to openExternalURL
}

func (s *desktop) mpBoundStringSignal(get func() string, set func(string)) *ui.Signal[string] {
	return s.mpBoundStringSignalOpts(get, set, false)
}

func (s *desktop) mpBoundStringSignalOpts(get func() string, set func(string), bumpSettings bool) *ui.Signal[string] {
	rx := s.rxInit()
	sig := ui.NewSignal(get())
	ui.Watch(sig.Get, func(v, _ string) {
		if get() != v {
			set(v)
			s.bumpMP()
			if bumpSettings {
				s.bumpSettings()
			}
		}
	})
	ui.Watch(func() string {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		return get()
	}, func(cur, _ string) {
		if sig.Peek() != cur {
			sig.Set(cur)
		}
	})
	return sig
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
	if s.mp.codexHostAuth != nil && s.mp.codexHostAuth.IsOfficialOAuth() {
		return s.mp.codexHostAuth
	}
	if s.probes != nil && s.probes["codex"].Account != nil && s.probes["codex"].Account.IsOfficialOAuth() {
		return s.probes["codex"].Account
	}
	return nil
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

type mpDetailTarget struct {
	selID   string
	provIdx int
}

// Tab 10: Model Providers — Split-pane Provider Workbench (left provider list + right model card canvas)
// with graceful narrow collapse, full arbitrary provider support, and rich per-model capability cards.
func (s *desktop) settingsModelProvidersPage(_ palette, narrow bool) {
	rx := s.rxInit()
	s.ensureSettingsInit()
	if s.mp.presetPicker && !s.mp.wizardOpen {
		s.initAddProviderWizardState()
	}

	ui.Dynamic(func() {
		_ = rx.language.Get()
		p := s.pal()
		s.settingsPageHeader(p,
			s.tr("Model Providers"),
			s.tr("Connect any custom or preset model provider, inspect model capabilities on cards, and route models across compatible agents."),
			func() {
				ui.Show(func() bool {
					_ = rx.mpRev.Get()
					return s.mp.wizardOpen
				}, func() {
					ui.Dynamic(func() {
						_ = rx.language.Get()
						settingsGlassButton(s.pal(), "mp-close-wizard-top", s.tr("Close"), kubai.X(), true, false, false, func() {
							s.closeAddProviderWizard()
						})
					})
				}, func() {
					ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
						ui.Dynamic(func() {
							_ = rx.probesRev.Get()
							_ = rx.connected.Get()
							_ = rx.language.Get()
							settingsGlassButton(s.pal(), "mp-refresh-catalog", s.tr("Refresh models"), kubai.RefreshCw(), true, s.probing, !s.connected, func() {
								s.probeWith(true)
								s.bumpProbes()
							})
						})
						lobeBtn(s.pal, "mp-add-provider-btn", s.trSig("Add provider"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Plus(),
						}).OnClick(s.openAddProviderWizard)
					})
				})
			},
		)
	})

	ui.Show(func() bool {
		_ = rx.mpRev.Get()
		return s.mp.wizardOpen
	}, func() {
		s.settingsAddProviderWizard(s.palPeek(), narrow)
	}, func() {
		targetMemo := ui.NewMemo(func() mpDetailTarget {
			_ = rx.mpRev.Get()
			_ = rx.settingsRev.Get()
			_ = rx.probesRev.Get()
			_ = rx.usageRev.Get()
			providers := s.settingsDraft.ModelProviders
			idx := s.ensureSelectedModelProvider(providers)
			return mpDetailTarget{selID: s.mp.selectedID, provIdx: idx}
		})

		renderDetail := func(detailNarrow bool) {
			detailWrap := ui.Column().Key("mp-detail-stage").Style(style.Width(style.Fill), style.Gap(10))
			if !detailNarrow {
				detailWrap.Style(style.Grow(1), style.Height(style.Fill), style.MinHeight(0))
			}
			s.applyTabContentReveal(
				detailWrap,
				"mp-detail",
				func() string {
					return "mp:" + targetMemo.Get().selID
				},
				func() int {
					_ = targetMemo.Get()
					return s.providerSelectedOrder(s.settingsDraft.ModelProviders)
				},
				settingsSubRevealDur,
				12,
				true,
				s.reduceMotion,
			)
			detailWrap.Children(func() {
				ui.Dynamic(func() {
					tgt := targetMemo.Get()
					if loginRT, isExclusiveLogin := parseExclusiveLoginProviderID(tgt.selID); isExclusiveLogin {
						s.settingsExclusiveLoginProviderDetail(s.palPeek(), loginRT, detailNarrow)
						return
					}
					switch tgt.selID {
					case builtinCodexProviderID:
						s.settingsBuiltinCodexDetail(s.palPeek(), detailNarrow)
					default:
						if tgt.provIdx >= 0 && tgt.provIdx < len(s.settingsDraft.ModelProviders) {
							s.settingsProviderDetailEditor(s.palPeek(), tgt.provIdx, detailNarrow)
						} else {
							s.settingsModelProvidersEmptyWelcome(s.palPeek())
						}
					}
				})
			})
		}

		if narrow {
			s.settingsProviderStripReactive(true, func() []domain.CustomModelProvider {
				return s.settingsDraft.ModelProviders
			})
			renderDetail(true)
			return
		}

		// Desktop Full-Height Left-Right Split Workbench (zero nested scrollbars or 540px clipping)
		ui.Row().Key("mp-split-workbench").Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0), style.Gap(14), style.Align(style.Stretch)).Children(func() {
			s.settingsProviderSidebar(s.palPeek(), s.settingsDraft.ModelProviders, -1)
			ui.Column().Key("mp-right-pane").Style(style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0)).Children(func() {
				renderDetail(false)
			})
		})
	})
}

// --- Desktop Left Provider Sidebar (Merged Cindy-style: Connected Logins + Custom Providers) ---

func (s *desktop) settingsProviderSidebar(_ palette, _ []domain.CustomModelProvider, _ int) int {
	rx := s.rxInit()
	searchSig := s.mpBoundStringSignal(
		func() string { return s.mp.providerSearch },
		func(v string) { s.mp.providerSearch = v },
	)

	ui.Column().Key("mp-provider-sidebar").Style(
		style.Width(224), style.NoShrink(true), style.Height(style.Fill), style.MinHeight(0),
		style.Radius(radiusCard), style.Overflow(style.Clip), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.BorderColor(settingsGlassCardBorder(p)),
				style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
			)
		}),
	).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
		// Top Search Box (stays persistently mounted so typing never loses focus)
		ui.Box().Style(
			style.Width(style.Fill), style.NoShrink(true), style.Padding(10, 10, 9, 10),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 1, 0),
		).Children(func() {
			s.glassSearchInput("mp-rail-search", searchSig, s.trSig("Search providers…"), 30)
		})

		// Independently scrollable Provider List (Zero duplication, zero unlogged-in accounts)
		ui.ScrollView().Key("mp-sidebar-scroll").Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill)).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(8, scrollbarGutter, 10, 8), style.Gap(12)).Children(func() {
				ui.Dynamic(func() {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					_ = rx.probesRev.Get()
					_ = rx.language.Get()
					p := s.palPeek()
					providers := s.settingsDraft.ModelProviders
					selectedIdx := s.ensureSelectedModelProvider(providers)
					codexAcc := s.resolvedCodexHostAccount()
					nativeCodexCount := len(s.detectedNativeCodexModels())
					searchQ := strings.ToLower(strings.TrimSpace(s.mp.providerSearch))

					renderRow := func(item mpStripCardItem) {
						hovered := ui.NewSignal(false)
						row := ui.ButtonBase().Key(item.key).Label(item.label).Style(
							style.Width(style.Fill), style.Height(46), style.Padding(0, 9), style.Gap(9),
							style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start),
							style.Cursor(style.CursorPointer), style.BorderWidth(1),
							s.palStyle(func(cp palette) style.Attr {
								if item.active {
									if cp.Nebula {
										return style.Of(
											style.Background(style.Transparent),
											style.BorderColor(style.Transparent),
											cp.TransitionAttr,
										)
									}
									return style.Of(
										style.Background(cp.SidebarRowSelected),
										style.BorderColor(cp.Accent.Alpha(0.55)),
										cp.TransitionAttr,
									)
								}
								return style.Of(
									style.Background(style.Transparent),
									style.BorderColor(style.Transparent),
									style.Hover(
										style.Background(settingsGlassHoverBg(cp)),
										style.BorderColor(settingsGlassHoverBorder(cp)),
									),
									cp.TransitionAttr,
								)
							}),
						)
						row.OnHover(func(in bool) { hovered.Set(in) })
						if item.active {
							ui.Effect(func() {
								_ = s.pal()
								row.Repaint()
							})
							row.Draw(func(pt *ui.Painter, r ui.Rect) {
								cp := s.palPeek()
								if cp.Nebula {
									paintLiquidActivePill(pt, r, radiusControl, cp, 1)
								}
							})
						}
						row.Children(func() {
							tone := ""
							if item.active {
								tone = "accent"
							}
							s.mpBrandTileNamed(p, item.logoSlug, item.title, 26, tone)

							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
								ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(5)).Children(func() {
									fw := style.Weight(550)
									if item.active {
										fw = 620
									}
									ui.Text(item.title).Style(
										style.FontSize(12.5), style.FontWeight(fw),
										style.TextColor(func() style.Color {
											cp := s.pal()
											if item.active || hovered.Get() {
												return cp.Text
											}
											return cp.TextMuted
										}),
										style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
									)
									if item.countStr != "" {
										ui.Text(item.countStr).Style(
											style.Font(func() string { return s.pal().CodeFont }),
											style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(580),
											style.TextColor(func() style.Color {
												cp := s.pal()
												if item.active {
													return cp.Accent
												}
												return cp.TextSubtle
											}),
											style.SingleLine(true), style.NoShrink(true),
										)
									} else if item.dotColor != nil {
										dotFn := item.dotColorFn
										if dotFn != nil {
											ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(dotFn), style.NoShrink(true))
										} else {
											dot := *item.dotColor
											ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(dot), style.NoShrink(true))
										}
									}
								})
								ui.Text(item.sub).Style(
									style.FontSize(11),
									style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
									style.SingleLine(true), style.Ellipsis("…"),
								)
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
						ui.Column().Style(style.Width(style.Fill), style.Gap(3)).Children(func() {
							ui.Text(s.tr("Subscriptions & logins")).Style(
								style.FontSize(11), style.FontWeight(620),
								style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
								style.Padding(2, 6, 3, 6), style.SingleLine(true),
							)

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
									id:         item.targetID,
									key:        "mp-rail-login-" + item.rtID,
									label:      item.title,
									title:      item.title,
									sub:        sub,
									logoSlug:   item.logoSlug,
									dotColor:   &dot,
									dotColorFn: s.palColor(func(cp palette) style.Color { return cp.Success }),
									active:     s.mp.selectedID == item.targetID,
									onClick:    func() { s.selectModelProvider(item.targetID) },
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
						ui.Column().Style(style.Width(style.Fill), style.Gap(3)).Children(func() {
							ui.Row().Style(style.Width(style.Fill), style.Padding(2, 6, 3, 6), style.Align(style.Center), style.Gap(5)).Children(func() {
								hdr := s.tr("Custom providers")
								if len(providers) > 0 {
									hdr = fmt.Sprintf("%s (%d)", hdr, len(providers))
								}
								ui.Text(hdr).Style(
									style.FontSize(11), style.FontWeight(620),
									style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
									style.SingleLine(true), style.Grow(1), style.MinWidth(0),
								)
								miniAdd := ui.ButtonBase().Key("mp-rail-quick-add").Label(s.trSig("Add provider")).Style(
									style.Width(21), style.Height(21), style.Radius(5),
									style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
									style.Cursor(style.CursorPointer), style.BorderWidth(1),
									s.palStyle(func(cp palette) style.Attr {
										return style.Of(
											style.BorderColor(style.Transparent),
											style.TextColor(cp.IconMuted),
											style.Hover(
												style.Background(cp.AccentSurface),
												style.BorderColor(cp.Accent.Alpha(0.35)),
												style.TextColor(cp.Accent),
											),
											cp.TransitionAttr,
										)
									}),
								)
								miniAdd.Children(func() {
									ui.Icon(kubai.Plus()).Style(style.FontSize(12))
								}).OnClick(s.openAddProviderWizard)
								overlay.Tooltip(miniAdd, s.trSig("Add provider"), overlay.TooltipProps{})
							})

							if len(providers) == 0 && searchQ == "" {
								emptyBtn := ui.ButtonBase().Key("mp-rail-empty-add").Label(s.trSig("Add any provider")).Style(
									style.Width(style.Fill), style.Padding(12, 10), style.Gap(5), style.Radius(10),
									style.Direction(style.Vertical), style.Align(style.Center), style.Cursor(style.CursorPointer),
									style.BorderWidth(1),
									s.palStyle(func(cp palette) style.Attr {
										return style.Of(
											style.Background(settingsGlassTint(cp, 0.32, 0.24)),
											style.BorderColor(cp.BorderSubtle),
											style.Hover(
												style.Background(cp.AccentSurface.Alpha(0.45)),
												style.BorderColor(cp.Accent.Alpha(0.45)),
											),
											cp.TransitionAttr,
										)
									}),
								)
								emptyBtn.Children(func() {
									ui.Box().Style(
										style.Width(26), style.Height(26), style.Radius(7),
										style.Align(style.Center), style.Justify(style.Center),
										style.BorderWidth(1),
										s.palStyle(func(cp palette) style.Attr {
											return style.Of(
												style.Background(cp.AccentSurface),
												style.BorderColor(cp.Accent.Alpha(0.28)),
											)
										}),
									).Children(func() {
										ui.Icon(kubai.Plus()).Style(
											style.FontSize(13),
											style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Accent })),
										)
									})
									ui.Text(s.trSig("Add any provider")).Style(
										style.FontSize(12), style.FontWeight(600),
										style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
										style.SingleLine(true),
									)
									ui.Text(s.trSig("OpenAI, Anthropic, Gemini, relays, Ollama, Magpie…")).Style(
										style.FontSize(10.5), style.LineHeight(1.38),
										style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
										style.TextAlign(style.Center),
									)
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
									provEnabled := prov.Enabled
									dot := p.TextSubtle.Alpha(0.42)
									if provEnabled {
										dot = p.Success
									}
									protoLbl := providerProtocolShortLabelFor(s, prov.API)
									if prov.UsesOAuth() {
										protoLbl = "OAuth"
									}
									sub := fmt.Sprintf("%s · %s", protoLbl, fmt.Sprintf(s.tr("%d models"), enabledCnt))
									provID := prov.ID
									renderRow(mpStripCardItem{
										id:       provID,
										key:      "mp-rail-" + provID,
										label:    prov.Name,
										title:    prov.Name,
										sub:      sub,
										logoSlug: provID,
										dotColor: &dot,
										dotColorFn: func() style.Color {
											cp := s.pal()
											if provEnabled {
												return cp.Success
											}
											return cp.TextSubtle.Alpha(0.42)
										},
										active:  idx == selectedIdx && s.mp.selectedID == provID,
										onClick: func() { s.selectModelProvider(provID) },
									})
								}
							}
						})
					}

					if len(visibleLogins) == 0 && len(filteredProvs) == 0 && searchQ != "" {
						ui.Row().Key("mp-sidebar-empty").Style(style.Width(style.Fill), style.Padding(12, 6), style.Justify(style.Center)).Children(func() {
							ui.Text(s.trSig("No matching providers")).Style(
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
							)
						})
					}
				})
			})
		})

		// Pinned Bottom Add Provider CTA when user already has providers
		ui.Show(func() bool {
			_ = rx.mpRev.Get()
			_ = rx.settingsRev.Get()
			return len(s.settingsDraft.ModelProviders) > 0
		}, func() {
			ui.Box().Style(
				style.Width(style.Fill), style.NoShrink(true), style.Padding(8, 9, 9, 9),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.BorderWidth(1, 0, 0, 0),
			).Children(func() {
				addBtn := ui.ButtonBase().Key("mp-sidebar-add-btn").Label(s.trSig("Add provider")).Style(
					style.Width(style.Fill), style.Height(32), style.Gap(5), style.Radius(8),
					style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
					style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(settingsGlassControlBg(p, false)),
							style.BorderColor(p.Border),
							style.TextColor(p.Text),
							style.Hover(
								style.Background(p.AccentSurface),
								style.BorderColor(p.Accent.Alpha(0.42)),
								style.TextColor(p.Accent),
							),
							p.TransitionAttr,
						)
					}),
				)
				addBtn.Children(func() {
					ui.Icon(kubai.Plus()).Style(style.FontSize(13), style.NoShrink(true))
					ui.Text(s.trSig("Add provider")).Style(style.FontSize(12), style.FontWeight(560), style.SingleLine(true))
				}).OnClick(s.openAddProviderWizard)
			})
		})
	})

	return s.providerSelectedOrder(s.settingsDraft.ModelProviders)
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
	id         string
	key        string
	label      string
	title      string
	sub        string
	logoSlug   string
	useLayer   bool
	dotColor   *style.Color
	dotColorFn func() style.Color
	countStr   string
	active     bool
	onClick    func()
}

type mpStripComputed struct {
	items   []mpStripCardItem
	cols    int
	itemIDs []string
}

func (s *desktop) settingsProviderStrip(_ palette, providers []domain.CustomModelProvider, _ int, narrow bool) int {
	return s.settingsProviderStripReactive(narrow, func() []domain.CustomModelProvider {
		return providers
	})
}

func (s *desktop) settingsProviderStripReactive(narrow bool, getProviders func() []domain.CustomModelProvider) int {
	rx := s.rxInit()
	const cardH float32 = 58

	searchSig := s.mpBoundStringSignal(
		func() string { return s.mp.providerSearch },
		func(v string) { s.mp.providerSearch = v },
	)

	computeStrip := func() mpStripComputed {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.probesRev.Get()
		_ = rx.language.Get()
		p := s.palPeek()
		providers := getProviders()
		selectedIdx := s.ensureSelectedModelProvider(providers)

		af := strings.ToLower(strings.TrimSpace(s.mp.agentFilter))
		if af != "" && !domain.IsCustomProviderEligibleRuntime(af) {
			af = ""
		}
		searchQ := strings.ToLower(strings.TrimSpace(s.mp.providerSearch))

		codexAcc := s.resolvedCodexHostAccount()
		codexLoggedIn := s.isLoginAccountConnected("codex")
		bridgeOn := s.settingsDraft.IsCodexPiBridgeEnabled()
		nativeCodexCount := len(s.detectedNativeCodexModels())
		syncedIDs := codexSyncedRuntimeIDs()

		var items []mpStripCardItem

		// 1. Connected Subscriptions & Logins (only genuinely logged-in accounts)
		if codexLoggedIn &&
			(af == "" || af == "codex" || (bridgeOn && slices.Contains(syncedIDs, af))) &&
			(searchQ == "" || strings.Contains("openai codex", searchQ)) {
			dot := p.Success
			sub := s.formatLoginAccountSidebarSub("codex", codexAcc, nativeCodexCount)
			items = append(items, mpStripCardItem{
				id:         builtinCodexProviderID,
				key:        "mp-rail-login-codex",
				label:      "OpenAI (Codex)",
				title:      "OpenAI (Codex)",
				sub:        sub,
				logoSlug:   "openai",
				dotColor:   &dot,
				dotColorFn: s.palColor(func(cp palette) style.Color { return cp.Success }),
				active:     s.mp.selectedID == builtinCodexProviderID,
				onClick:    func() { s.selectModelProvider(builtinCodexProviderID) },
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
			if af != "" && af != item.rtID {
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
				id:         item.targetID,
				key:        "mp-rail-login-" + item.rtID,
				label:      item.title,
				title:      item.title,
				sub:        sub,
				logoSlug:   item.rtID,
				dotColor:   &dot,
				dotColorFn: s.palColor(func(cp palette) style.Color { return cp.Success }),
				active:     s.mp.selectedID == item.targetID,
				onClick:    func() { s.selectModelProvider(item.targetID) },
			})
		}

		// 2. Configured Custom Providers
		for i := range providers {
			idx := i
			prov := providers[idx]
			norm := prov.Clone()
			if af != "" && !norm.SupportsRuntime(af) && !slices.Contains(norm.Agents, af) {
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
			provEnabled := prov.Enabled
			dot := p.TextSubtle.Alpha(0.42)
			if provEnabled {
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
				dotColorFn: func() style.Color {
					cp := s.pal()
					if provEnabled {
						return cp.Success
					}
					return cp.TextSubtle.Alpha(0.42)
				},
				active:  idx == selectedIdx && s.mp.selectedID == provID,
				onClick: func() { s.selectModelProvider(provID) },
			})
		}

		cols := len(items)
		if narrow {
			cols = min(len(items), 2)
		} else if cols > 4 {
			cols = 4
		} else if cols < 3 && cols > 0 {
			cols = 3
		}
		itemIDs := make([]string, len(items))
		for i, it := range items {
			itemIDs[i] = it.id
		}
		return mpStripComputed{items: items, cols: cols, itemIDs: itemIDs}
	}

	stripMemo := ui.NewMemoFunc(computeStrip, nil)

	stripWrap := ui.Column().Key("mp-provider-strip-wrap").Style(style.Width(style.Fill), style.Gap(10))
	reflow := newGridReflow(stripWrap, "mp-provider-grid", func() gridReflowSpec {
		st := stripMemo.Get()
		return gridReflowSpec{
			ItemIDs:      st.itemIDs,
			Cols:         st.cols,
			CardH:        cardH,
			Gap:          8,
			Narrow:       narrow,
			ReduceMotion: s.reduceMotion(),
			Instant:      s.themeWaveActive(),
		}
	})

	stripWrap.Children(func() {
		ui.Row().Key("mp-strip-toolbar").Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Wrap(true)).Children(func() {
			ui.Text(s.trSig("Providers")).Style(
				style.FontSize(12), style.FontWeight(620),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.Padding(0, 4, 0, 2), style.SingleLine(true),
			)
			ui.Box().Style(
				style.Width(3), style.Height(3), style.Radius(2),
				style.Background(s.palColor(func(p palette) style.Color { return p.BorderStrong })),
				style.NoShrink(true),
			)
			ui.Text(s.trSig("Agent filter")).Style(
				style.FontSize(11.5), style.FontWeight(540),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.SingleLine(true),
			)

			s.mpAgentLensPill(s.palPeek(), "mp-agent-filter-clear", "", s.trSig("All"), func() bool {
				_ = rx.mpRev.Get()
				af := strings.TrimSpace(s.mp.agentFilter)
				return af == "" || !domain.IsCustomProviderEligibleRuntime(af)
			}, func() {
				s.mp.agentFilter = ""
				s.bumpMP()
			})
			for _, desc := range domain.CustomProviderRuntimes() {
				rt := desc.ID
				s.mpAgentLensPill(s.palPeek(), "mp-compat-"+rt, rt, func() string { return runtimeName(rt) }, func() bool {
					_ = rx.mpRev.Get()
					return s.mp.agentFilter == rt
				}, func() {
					if s.mp.agentFilter == rt {
						s.mp.agentFilter = ""
					} else {
						s.mp.agentFilter = rt
					}
					s.bumpMP()
				})
			}

			ui.Spacer()

			ui.Show(func() bool {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				return len(getProviders()) >= 4 || strings.TrimSpace(s.mp.providerSearch) != ""
			}, func() {
				ui.Box().Style(style.Width(196), style.NoShrink(true)).Children(func() {
					s.glassSearchInput("mp-rail-search", searchSig, s.trSig("Search providers…"), 28)
				})
			})
		})

		ui.Dynamic(func() {
			st := stripMemo.Get()
			if len(st.items) == 0 {
				ui.Row().Key("mp-provider-empty").Style(
					style.Width(style.Fill), style.Padding(14, 16), style.Radius(12),
					style.Align(style.Center), style.Justify(style.Center), style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.BorderColor(settingsGlassCardBorder(p)),
							searchEmptyStateTransition(p, s.reduceMotion(), s.themeWaveActive()),
						)
					}),
				).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
					ui.Text(s.trSig("No matching providers")).Style(
						style.FontSize(12.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
				})
				return
			}

			cols := st.cols
			if cols < 1 {
				cols = 1
			}
			ui.Column().Key("mp-provider-strip").Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
				for rowStart := 0; rowStart < len(st.items); rowStart += cols {
					rowEnd := min(rowStart+cols, len(st.items))
					rowIdx := rowStart / cols
					ui.Row().Key(fmt.Sprintf("mp-provider-row-%d", rowIdx)).Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
						for colIdx, it := range st.items[rowStart:rowEnd] {
							cardItem := it
							rIdx, cIdx := rowIdx, colIdx
							hovered := ui.NewSignal(false)
							card := ui.ButtonBase().Key(cardItem.key).Label(cardItem.label).Style(
								style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(cardH),
								style.Padding(0, 12), style.Gap(10), style.Radius(12),
								style.Align(style.Center), style.Justify(style.Start),
								style.Cursor(style.CursorPointer), style.BorderWidth(1.5),
								s.palStyle(func(cp palette) style.Attr {
									if cardItem.active {
										if cp.Nebula {
											return style.Of(
												style.Background(cp.AccentSurface),
												style.BorderColor(cp.Accent),
												style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 14, Spread: 0, Color: cp.Accent.Alpha(0.14)}),
												cp.TransitionAttr,
											)
										}
										return style.Of(
											style.Background(cp.SidebarRowSelected),
											style.BorderColor(cp.Accent),
											cp.TransitionAttr,
										)
									}
									return style.Of(
										style.Background(settingsGlassTint(cp, 0.58, 0.52)),
										style.BorderColor(cp.Border),
										style.Hover(
											style.Background(settingsGlassControlBg(cp, true)),
											style.BorderColor(cp.BorderStrong),
										),
										cp.TransitionAttr,
									)
								}),
							)
							card.OnHover(func(in bool) { hovered.Set(in) })
							reflow.Bind(card, cardItem.id, func() int { return rIdx }, func() int { return cIdx })

							card.Children(func() {
								if cardItem.useLayer {
									ui.Box().Style(
										style.Width(30), style.Height(30), style.Radius(8),
										style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
										style.BorderWidth(1),
										s.palStyle(func(cp palette) style.Attr {
											if cardItem.active {
												return style.Of(
													style.Background(cp.Accent.Alpha(0.12)),
													style.BorderColor(cp.Accent.Alpha(0.30)),
													style.TextColor(cp.Accent),
												)
											}
											return style.Of(
												style.Background(settingsGlassTint(cp, 0.62, 0.44)),
												style.BorderColor(cp.BorderSubtle),
												style.TextColor(cp.Text),
											)
										}),
									).Children(func() {
										ui.Icon(kubai.Layers()).Style(style.FontSize(15))
									})
								} else {
									tone := ""
									if cardItem.active {
										tone = "accent"
									}
									s.mpBrandTileNamed(s.palPeek(), cardItem.logoSlug, cardItem.title, 30, tone)
								}

								ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
										ui.Text(cardItem.title).Style(
											style.FontSize(13), style.FontWeight(580),
											style.TextColor(func() style.Color {
												cp := s.pal()
												if cardItem.active || hovered.Get() {
													return cp.Text
												}
												return cp.TextMuted
											}),
											style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
										)
										if cardItem.countStr != "" {
											ui.Text(cardItem.countStr).Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(560),
												style.TextColor(func() style.Color {
													cp := s.pal()
													if cardItem.active {
														return cp.Accent
													}
													return cp.TextSubtle
												}),
												style.SingleLine(true), style.NoShrink(true),
											)
										} else if cardItem.dotColor != nil {
											if cardItem.dotColorFn != nil {
												ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(cardItem.dotColorFn), style.NoShrink(true))
											} else {
												dot := *cardItem.dotColor
												ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(dot), style.NoShrink(true))
											}
										}
									})
									ui.Text(cardItem.sub).Style(
										style.FontSize(11),
										style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
										style.SingleLine(true), style.Ellipsis("…"),
									)
								})
							}).OnClick(cardItem.onClick)
						}
						for pad := rowEnd - rowStart; pad < cols; pad++ {
							ui.Box().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(cardH), style.Padding(0, 12), style.BorderWidth(1.5), style.BorderColor(style.Transparent))
						}
					})
				}
			})
		})
	})

	return s.providerSelectedOrder(getProviders())
}

// --- Built-in OpenAI (Codex) Source Detail Panel (Model Cards) ---

func (s *desktop) settingsBuiltinCodexDetail(_ palette, narrow bool) {
	rx := s.rxInit()
	syncedIDs := codexSyncedRuntimeIDs()

	computeCodex := func() (nativeModels, visible []domain.ModelInfo, hasSpeed bool, q string) {
		_ = rx.probesRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.mpRev.Get()
		nativeModels = s.detectedNativeCodexModels()
		q = strings.ToLower(strings.TrimSpace(s.mp.codexModelQuery))
		visible = make([]domain.ModelInfo, 0, len(nativeModels))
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
		return nativeModels, visible, hasSpeed, q
	}

	codexSearchSig := s.mpBoundStringSignal(
		func() string { return s.mp.codexModelQuery },
		func(v string) { s.mp.codexModelQuery = v },
	)

	renderCodexHeader := func() {
		ui.Column().Style(style.Width(style.Fill), style.Gap(10), style.Padding(0, 0, 10, 0)).Children(func() {
			// 1. Compact Hero Card (Codex login & native models are shared by default)
			ui.Column().Key("mp-codex-hero").Style(
				style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.BorderColor(settingsGlassCardBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
					)
				}),
			).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
				ui.Dynamic(func() {
					_ = rx.probesRev.Get()
					_ = rx.settingsRev.Get()
					_ = rx.mpRev.Get()
					_ = rx.language.Get()
					codexAcc := s.resolvedCodexHostAccount()
					loggedIn := s.isLoginAccountConnected("codex")

					ui.Row().Style(style.Width(style.Fill), style.Padding(12, 15), style.Gap(12), style.Align(style.Center), style.Wrap(true)).Children(func() {
						tone := ""
						if loggedIn {
							tone = "success"
						}
						s.mpBrandTileNamed(s.palPeek(), "openai", "OpenAI (Codex)", 36, tone)

						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
							ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
								ui.Text("OpenAI (Codex)").Style(
									style.FontSize(15), style.FontWeight(660),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								)
								if loggedIn && codexAcc != nil && codexAcc.Plan != "" {
									s.mpQuietBadge(s.palPeek(), codexAcc.Plan, true, false)
								}
								if loggedIn {
									s.mpStatusDotPill(s.palPeek(), "ok", s.tr("Connected"))
								} else {
									s.mpStatusDotPill(s.palPeek(), "muted", s.tr("Codex not signed in"))
								}
							})
							sub := s.tr("Sign in with Codex CLI (`codex login`) to enable automatic bridging.")
							if loggedIn && codexAcc != nil {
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
							ui.Text(sub).Style(
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true), style.Ellipsis("…"),
							)
						})
					})
				})
			})

			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Wrap(true), style.Padding(0, 2)).Children(func() {
				ui.Text(func() string {
					_ = rx.language.Get()
					_, visible, _, _ := computeCodex()
					return fmt.Sprintf("%s (%d)", s.tr("Models"), len(visible))
				}).Style(
					style.FontSize(12.5), style.FontWeight(620),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
				ui.Spacer()
				ui.Show(func() bool {
					nativeModels, _, _, q := computeCodex()
					return len(nativeModels) >= 4 || q != ""
				}, func() {
					ui.Box().Style(style.Width(200), style.NoShrink(true)).Children(func() {
						s.glassSearchInput("mp-codex-search", codexSearchSig, s.trSig("Search models…"), 30)
					})
				})
			})

			ui.Show(func() bool {
				nativeModels, _, _, _ := computeCodex()
				return len(nativeModels) > 0
			}, func() {
				s.mpCapabilityFilterBarReactive("mp-codex", &s.mp.codexCapFilter, func() bool {
					_, _, hasSpeed, _ := computeCodex()
					return hasSpeed
				})
			})

			ui.Dynamic(func() {
				_ = rx.language.Get()
				nativeModels, visible, _, _ := computeCodex()
				if len(nativeModels) == 0 {
					s.settingsFlatGroup(s.palPeek(), "", func() {
						nebulaEmptyState(s.pal, kubai.Layers(),
							s.trSig("No models available"),
							s.trSig("Sign in with Codex CLI (`codex login`) to view and share native Codex models."),
							"", nil)
					})
				} else if len(visible) == 0 {
					s.settingsFlatGroup(s.palPeek(), "", func() {
						nebulaEmptyState(s.pal, kubai.Search(), s.trSig("No matching models"), "", "", nil)
					})
				}
			})
		})
	}

	cols := 2
	if narrow {
		cols = 1
	}

	findCodexModel := func(id string) (domain.ModelInfo, bool) {
		for _, m := range s.detectedNativeCodexModels() {
			if m.ID == id {
				return m, true
			}
		}
		return domain.ModelInfo{}, false
	}

	renderCodexRow := func(r mpNativeCardRow) {
		ids := []string{r.id0}
		if r.count > 1 {
			ids = append(ids, r.id1)
		}
		ui.Box().Key(fmt.Sprintf("mp-codex-grid-r-%d", r.rowIdx)).Style(style.Width(style.Fill), style.Padding(0, 0, 10, 0)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
				rendered := 0
				for _, mid := range ids {
					m, found := findCodexModel(mid)
					if !found {
						continue
					}
					rendered++
					caps := m.ResolveCapabilities("codex")
					s.mpModelCard(s.palPeek(), mpModelCardOpts{
						Key:         "mp-codex-card-" + m.ID,
						LogoRuntime: "codex",
						LogoModelID: m.ID,
						Name:        m.Name,
						ModelID:     m.ID,
						Caps:        caps,
						TopRight: func() {
							if m.IsDefault {
								s.mpQuietBadge(s.palPeek(), s.tr("Default"), true, false)
							}
						},
						FooterLeft: func() {
							s.mpQuietAgentChip(s.palPeek(), "codex")
							if r.bridgeOn && r.loggedIn {
								for _, sid := range syncedIDs {
									s.mpQuietAgentChip(s.palPeek(), sid)
								}
							}
						},
					})
				}
				for pad := rendered; pad < r.cols; pad++ {
					mpModelCardGridPlaceholder()
				}
			})
		})
	}

	buildRows := func(includeHeader bool) []mpNativeCardRow {
		_, visible, _, _ := computeCodex()
		probeRev := rx.probesRev.Get()
		lang := rx.language.Get()
		bridgeOn := s.settingsDraft.IsCodexPiBridgeEnabled()
		loggedIn := s.isLoginAccountConnected("codex")
		rowCount := (len(visible) + cols - 1) / cols
		capN := rowCount
		if includeHeader {
			capN++
		}
		out := make([]mpNativeCardRow, 0, capN)
		if includeHeader {
			out = append(out, mpNativeCardRow{key: "__codex_hdr__", isHeader: true})
		}
		for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
			start := rowIdx * cols
			end := min(start+cols, len(visible))
			item := mpNativeCardRow{
				rowIdx:   rowIdx,
				cols:     cols,
				count:    end - start,
				id0:      visible[start].ID,
				rev:      probeRev,
				lang:     lang,
				bridgeOn: bridgeOn,
				loggedIn: loggedIn,
			}
			if end-start > 1 {
				item.id1 = visible[start+1].ID
			}
			item.key = fmt.Sprintf("r:%d:%s|%s", rowIdx, item.id0, item.id1)
			out = append(out, item)
		}
		return out
	}

	if narrow {
		renderCodexHeader()
		ui.For(func() []mpNativeCardRow { return buildRows(false) }, func(r mpNativeCardRow) string { return r.key }, renderCodexRow)
		return
	}

	listEl := ui.List(
		func() []mpNativeCardRow { return buildRows(true) },
		func(r mpNativeCardRow) string { return r.key },
		func(r mpNativeCardRow, _ ui.ListRow) {
			if r.isHeader {
				renderCodexHeader()
				return
			}
			renderCodexRow(r)
		},
	)
	listEl.TrackScroll(s.mp.codexList.ensureScroll())
	s.mp.codexList.boundsFn = listEl.Bounds
	s.mp.codexList.scrollTo = listEl.ScrollTo
	listEl.Key("mp-codex-list").
		Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0), style.Padding(0, 14, 14, 0)).
		ScrollbarInsets(style.Pad(4, 0, 10, 0))
}

// --- Sticky Save Footer ---

func (s *desktop) settingsModelProvidersFooter(_ palette, padX, maxW float32) {
	rx := s.rxInit()
	isDirty := func() bool {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		return s.modelProvidersDirty()
	}
	isSaving := func() bool {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		return s.settingsSaving
	}
	showFooter := func() bool {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		return !s.mp.wizardOpen && (s.modelProvidersDirty() || s.settingsSaving)
	}
	onRevert := func() {
		s.resetModelProvidersDraft()
		s.bumpMP()
		s.bumpSettings()
	}
	onSave := func() {
		s.saveModelProvidersDraft()
		s.bumpMP()
		s.bumpSettings()
	}

	ui.Show(showFooter, func() {
		ui.Row().Key("settings-mp-footer").Style(
			style.Width(style.Fill), style.NoShrink(true), style.Justify(style.Center),
			style.Padding(12, padX),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(1, 0, 0, 0),
		).MaterialFunc(func() ui.Material {
			p := s.pal()
			return translucentGlassMaterial(p, settingsRailBase(p), 0.56, 0.50)
		}).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.MaxWidth(maxW), style.MinWidth(0), style.Gap(10), style.Align(style.Center)).Children(func() {
				ui.Show(isDirty, func() {
					ui.Box().Style(
						style.Width(7), style.Height(7), style.Radius(4),
						style.Background(s.palColor(func(p palette) style.Color { return p.Warning })),
						style.NoShrink(true),
					)
					ui.Text(s.trSig("Unsaved changes")).Style(
						style.FontSize(12), style.FontWeight(550),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
						style.Grow(1),
					)
				}, func() {
					ui.Spacer()
				})

				disabledRevert := func() bool { return !isDirty() || isSaving() }
				disabledSave := func() bool { return !isDirty() || isSaving() }

				ui.Show(func() bool { return s.pal().Nebula }, func() {
					nebulaSecondaryButton(s.pal, "mp-reset-btn", s.trSig("Revert"), kubai.RotateCcw(), 28, disabledRevert, onRevert)
					nebulaGradientButton(s.pal, "mp-save-btn", s.trSig("Save & apply"), kubai.Save(), 28, disabledSave, onSave)
				}, func() {
					lobeBtn(s.pal, "mp-reset-btn", s.trSig("Revert"), btnOpts{
						Variant:    action.Default,
						Size:       ltheme.Small,
						Icon:       kubai.RotateCcw(),
						DisabledFn: disabledRevert,
					}).OnClick(onRevert)

					lobeBtn(s.pal, "mp-save-btn", s.trSig("Save & apply"), btnOpts{
						Variant:    action.Primary,
						Size:       ltheme.Small,
						Icon:       kubai.Save(),
						LoadingFn:  isSaving,
						DisabledFn: func() bool { return !isDirty() },
					}).OnClick(onSave)
				})
			})
		})
	})
}

// --- Unified Kephal Frosted Glass Primitives for Model Providers ---

func (s *desktop) mpAgentLensPill(_ palette, key, rt string, label func() string, active func() bool, onClick func()) {
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(8),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			if active != nil && active() {
				return style.Of(
					style.Background(p.AccentSurface),
					style.BorderColor(p.Accent.Alpha(0.40)),
					style.TextColor(p.Accent),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(settingsGlassTint(p, 0.44, 0.34)),
				style.BorderColor(p.BorderSubtle),
				style.TextColor(p.TextMuted),
				style.Hover(
					style.Background(settingsGlassHoverBg(p)),
					style.BorderColor(settingsGlassHoverBorder(p)),
					style.TextColor(p.Text),
				),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		if rt == "" {
			ui.Icon(kubai.Globe()).Style(style.FontSize(12), style.NoShrink(true))
		} else {
			runtimeLogo(rt, 13)
		}
		ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(540), style.SingleLine(true))
	}).OnClick(onClick)
}

func (s *desktop) mpGlassTextField(key string, value *ui.Signal[string], placeholder func() string, mono bool, height float32) *ui.TextInputElement {
	if height <= 0 {
		height = 34
	}
	box := ui.Row().Key(key+"-box").Style(style.Width(style.Fill), style.Height(height), style.Padding(0, 11), style.Align(style.Center))
	styleGlassField(box, s.pal, nil)
	var in *ui.TextInputElement
	box.Children(func() {
		in = glassTextInput(s.pal, value)
		in.Placeholder(placeholder)
		if mono {
			in.Key(key).Label(placeholder).FocusRing(false).Style(
				style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.Grow(1), style.MinWidth(0),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontSize(12),
			)
		} else {
			in.Key(key).Label(placeholder).FocusRing(false).Style(
				style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.Grow(1), style.MinWidth(0),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.FontSize(12.5),
			)
		}
	})
	return in
}

func (s *desktop) mpBoundTextField(key string, get func() string, set func(string), bumpSettings bool, placeholder func() string, mono bool, height float32) *ui.TextInputElement {
	sig := s.mpBoundStringSignalOpts(get, set, bumpSettings)
	return s.mpGlassTextField(key, sig, placeholder, mono, height)
}

func (s *desktop) mpBrandTile(p palette, brandID string, size float32, tone string) {
	s.mpBrandTileNamed(p, brandID, brandID, size, tone)
}

func (s *desktop) mpModelIconTile(_ palette, rt, modelID string) {
	ui.Box().Style(
		style.Width(30), style.Height(30), style.Radius(8),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.Background(settingsGlassTint(p, 0.50, 0.36)),
				style.BorderColor(p.BorderSubtle),
			)
		}),
	).Children(func() {
		modelLogo(rt, modelID, 16)
	})
}

func (s *desktop) mpStatusDotPill(_ palette, state, label string) {
	pillColors := func(p palette) (bg, bd, fg, dot style.Color, showDot bool) {
		bg, bd, fg, dot = p.Surface, p.BorderSubtle, p.TextSubtle, p.TextSubtle.Alpha(0.45)
		switch state {
		case "ok":
			bg, bd, fg, dot, showDot = p.SuccessSurface, p.Success.Alpha(0.26), p.Success, p.Success, true
		case "accent":
			bg, bd, fg, dot, showDot = p.AccentSurface, p.Accent.Alpha(0.28), p.Accent, p.Accent, true
		case "warn":
			bg, bd, fg, dot, showDot = p.WarningSurface, p.Warning.Alpha(0.28), p.Warning, p.Warning, true
		}
		return bg, bd, fg, dot, showDot
	}
	showDot := state == "ok" || state == "accent" || state == "warn"
	ui.Row().Style(
		style.Height(20), style.Padding(0, 8), style.Gap(5), style.Radius(999),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, bd, fg, _, _ := pillColors(p)
			return style.Of(style.Background(bg), style.BorderColor(bd), style.TextColor(fg))
		}),
	).Children(func() {
		if showDot {
			ui.Box().Style(
				style.Width(6), style.Height(6), style.Radius(3), style.NoShrink(true),
				style.Background(func() style.Color {
					_, _, _, dot, _ := pillColors(s.pal())
					return dot
				}),
			)
		}
		ui.Text(label).Style(style.FontSize(11), style.FontWeight(580), style.SingleLine(true))
	})
}

func (s *desktop) mpQuietBadge(_ palette, label string, accent, mono bool) {
	ui.Row().Style(
		style.Height(19), style.Padding(0, 6), style.Radius(radiusBadge),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, bd, fg := settingsGlassTrackBg(p), p.BorderSubtle, p.TextMuted
			if accent {
				bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.28), p.Accent
			}
			return style.Of(style.Background(bg), style.BorderColor(bd), style.TextColor(fg))
		}),
	).Children(func() {
		if mono {
			ui.Text(label).Style(
				style.FontSize(10.5), style.FontWeight(560), style.SingleLine(true),
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontFeatures("tnum"),
			)
		} else {
			ui.Text(label).Style(style.FontSize(10.5), style.FontWeight(560), style.SingleLine(true))
		}
	})
}

func (s *desktop) mpQuietAgentChip(_ palette, rt string) {
	ui.Row().Style(
		style.Height(22), style.Padding(0, 7, 0, 5), style.Gap(5), style.Radius(6),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.Background(settingsGlassTint(p, 0.48, 0.36)),
				style.BorderColor(p.BorderSubtle),
			)
		}),
	).Children(func() {
		runtimeLogo(rt, 12)
		ui.Text(runtimeShortName(rt)).Style(
			style.FontSize(11), style.FontWeight(540),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			style.SingleLine(true),
		)
	})
}

func (s *desktop) renderAgentSelectChip(_ palette, key, rt string, cap *domain.CustomProviderCapability, selected, disabled func() bool, onClick func()) {
	isSel := func() bool { return selected != nil && selected() }
	isDis := func() bool { return disabled != nil && disabled() }

	btn := ui.ButtonBase().Key(key).Label(runtimeName(rt)).Disabled(isDis).Style(
		style.Height(30), style.Padding(0, 10, 0, 8), style.Gap(6), style.Radius(8),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			if isDis() {
				return style.Of(
					style.Opacity(0.38),
					style.Cursor(style.CursorNotAllowed),
					style.Background(settingsGlassTrackBg(p)),
					style.BorderColor(p.BorderSubtle),
					p.TransitionAttr,
				)
			}
			if isSel() {
				return style.Of(
					style.Cursor(style.CursorPointer),
					style.Background(p.AccentSurface),
					style.BorderColor(p.Accent.Alpha(0.45)),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Cursor(style.CursorPointer),
				style.Background(settingsGlassTint(p, 0.48, 0.36)),
				style.BorderColor(p.Border),
				style.Hover(
					style.Background(settingsGlassHoverBg(p)),
					style.BorderColor(settingsGlassHoverBorder(p)),
				),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		runtimeLogo(rt, 14)
		ui.Text(runtimeName(rt)).Style(
			style.FontSize(12), style.FontWeight(540),
			style.TextColor(func() style.Color {
				p := s.pal()
				if isSel() {
					return p.Text
				}
				return p.TextMuted
			}),
			style.SingleLine(true),
		)
		ui.Show(isSel, func() {
			ui.Icon(kubai.Check()).Style(
				style.FontSize(11.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				style.NoShrink(true),
			)
		})
	})
	if onClick != nil {
		btn.OnClick(func() {
			if !ui.Untrack(isDis) {
				onClick()
			}
		})
	}
	if cap != nil && len(cap.SupportedAPIs) > 0 {
		rx := s.rxInit()
		overlay.Tooltip(btn, func() string {
			_ = rx.language.Get()
			if !isDis() {
				return ""
			}
			return fmt.Sprintf(s.tr("Supported protocols: %s"), formatSupportedProtocolList(cap))
		}, overlay.TooltipProps{})
	}
}

func (s *desktop) renderSmallTogglePill(_ palette, key string, label func() string, active func() bool, onClick func()) {
	isActive := func() bool { return active != nil && active() }
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Height(24), style.Padding(0, 9), style.Gap(4), style.Radius(radiusPill),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			if isActive() {
				return style.Of(
					style.Background(p.AccentSurface),
					style.BorderColor(p.Accent.Alpha(0.42)),
					style.TextColor(p.Accent),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(settingsGlassTint(p, 0.42, 0.32)),
				style.BorderColor(p.BorderSubtle),
				style.TextColor(p.TextMuted),
				style.Hover(
					style.Background(settingsGlassHoverBg(p)),
					style.BorderColor(settingsGlassHoverBorder(p)),
				),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		ui.Text(label).Style(style.FontSize(11), style.FontWeight(540), style.SingleLine(true))
	}).OnClick(onClick)
}

func (s *desktop) renderSmallIconTogglePill(_ palette, key string, label func() string, icon *ui.SVG, active func() bool, onClick func()) {
	isActive := func() bool { return active != nil && active() }
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Height(25), style.Padding(0, 9), style.Gap(4.5), style.Radius(radiusPill),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			if isActive() {
				return style.Of(
					style.Background(p.AccentSurface),
					style.BorderColor(p.Accent.Alpha(0.42)),
					style.TextColor(p.Accent),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(settingsGlassTint(p, 0.42, 0.32)),
				style.BorderColor(p.BorderSubtle),
				style.TextColor(p.TextMuted),
				style.Hover(
					style.Background(settingsGlassHoverBg(p)),
					style.BorderColor(settingsGlassHoverBorder(p)),
				),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(style.FontSize(11), style.NoShrink(true))
		}
		ui.Text(label).Style(style.FontSize(11), style.FontWeight(540), style.SingleLine(true))
	}).OnClick(onClick)
}

type mpAgentScopeState struct {
	api          domain.ProviderAPI
	parentAgents []string
	effAgents    []string
	hasOverride  bool
}

func (st mpAgentScopeState) matchesParent() bool {
	if !st.hasOverride {
		return true
	}
	if len(st.effAgents) != len(st.parentAgents) {
		return false
	}
	for _, a := range st.parentAgents {
		if !slices.Contains(st.effAgents, a) {
			return false
		}
	}
	return true
}

// mpModelAgentScopePill renders a compact frosted pill with active agent logos that opens a
// Liquid Glass checklist popover to configure per-model execution agents cleanly on each card.
func (s *desktop) mpModelAgentScopePill(
	key string,
	getState func() mpAgentScopeState,
	onToggle func(rt string),
	onReset func(),
) {
	rx := s.rxInit()
	eligible := domain.CustomProviderRuntimes()
	popOpen := ui.NewSignal(s.mp.modelAgentPopOpen && s.mp.modelAgentPopKey == key)

	ui.Watch(popOpen.Get, func(open, prev bool) {
		if prev && !open && s.mp.modelAgentPopKey == key && s.mp.modelAgentPopOpen {
			s.mp.modelAgentPopOpen = false
			s.bumpMP()
		}
	})
	ui.Watch(func() bool {
		_ = rx.mpRev.Get()
		return s.mp.modelAgentPopOpen && s.mp.modelAgentPopKey == key
	}, func(shouldOpen, _ bool) {
		if popOpen.Peek() != shouldOpen {
			popOpen.Set(shouldOpen)
		}
	})

	triggerLabelFn := func() string {
		_ = rx.language.Get()
		st := getState()
		switch {
		case st.matchesParent():
			return s.tr("Provider default")
		case len(st.effAgents) == 1:
			return fmt.Sprintf(s.tr("Only %s"), runtimeShortName(st.effAgents[0]))
		default:
			return fmt.Sprintf("%d/%d", len(st.effAgents), len(st.parentAgents))
		}
	}

	btn := ui.ButtonBase().Key("mp-scope-btn-"+key).Label(triggerLabelFn).Style(
		style.Height(24), style.Padding(0, 7), style.Gap(4.5), style.Radius(radiusControl),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			st := getState()
			open := popOpen.Get()
			matches := st.matchesParent()
			if open {
				return style.Of(
					style.Background(p.AccentSurface),
					style.BorderColor(p.Accent.Alpha(0.45)),
					style.TextColor(p.Accent),
					p.TransitionAttr,
				)
			}
			if !matches {
				return style.Of(
					style.Background(p.AccentSurface),
					style.BorderColor(p.Accent.Alpha(0.32)),
					style.TextColor(p.Accent),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(settingsGlassTint(p, 0.44, 0.34)),
				style.BorderColor(p.BorderSubtle),
				style.TextColor(p.TextMuted),
				style.Hover(
					style.Background(settingsGlassHoverBg(p)),
					style.BorderColor(settingsGlassHoverBorder(p)),
				),
				p.TransitionAttr,
			)
		}),
	)

	btn.Children(func() {
		ui.Dynamic(func() {
			st := getState()
			ui.Row().Style(style.Gap(3), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				maxIcons := min(len(st.effAgents), 4)
				for i := 0; i < maxIcons; i++ {
					runtimeLogo(st.effAgents[i], 11.5)
				}
			})
		})
		ui.Text(triggerLabelFn).Style(style.FontSize(10.5), style.FontWeight(540), style.SingleLine(true))
		ui.Icon(kubai.ChevronDown()).Style(style.FontSize(10), style.Opacity(0.75), style.NoShrink(true))
	})

	btn.OnClick(func() {
		if popOpen.Peek() {
			s.mp.modelAgentPopOpen = false
			popOpen.Set(false)
		} else {
			s.mp.modelAgentPopKey = key
			s.mp.modelAgentPopOpen = true
			popOpen.Set(true)
		}
		s.bumpMP()
	})

	ui.PopoverBase(btn, popOpen, func(panel ui.Element) {
		panel.Key("mp-scope-pop-"+key).Style(
			style.Width(248), style.Padding(10), style.Radius(14),
			style.BorderWidth(1), style.Overflow(style.Clip),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(
					style.BorderColor(liquidGlassBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: liquidGlassShadow(p)}),
					style.TextColor(p.Text),
					panelCornerOpenTransition(motion.Bottom, s.reduceMotion(), p.InstantTransition),
				)
			}),
		).MaterialFunc(func() ui.Material {
			return liquidPopoverMaterial(s.pal(), false)
		})

		panel.Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Gap(6)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Padding(0, 2, 2, 2)).Children(func() {
					ui.Text(s.trSig("Agent scope")).Style(
						style.FontSize(12), style.FontWeight(620),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
					ui.Spacer()
					if onReset != nil {
						ui.Show(func() bool { return !getState().matchesParent() }, func() {
							rst := ui.ButtonBase().Key("mp-scope-rst-"+key).Label(s.trSig("Inherit provider default")).Style(
								style.Height(20), style.Padding(0, 6), style.Radius(5),
								style.Align(style.Center), style.Cursor(style.CursorPointer),
								s.palStyle(func(p palette) style.Attr {
									return style.Hover(style.Background(settingsGlassHoverBg(p)))
								}),
							)
							rst.Children(func() {
								ui.Text(s.trSig("Inherit provider default")).Style(
									style.FontSize(10.5), style.FontWeight(550),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
									style.SingleLine(true),
								)
							}).OnClick(onReset)
						})
					}
				})

				for _, desc := range eligible {
					rtID := desc.ID
					isAllowed := func() bool {
						st := getState()
						return slices.Contains(st.parentAgents, rtID) && domain.ProviderAPISupportsRuntime(st.api, rtID)
					}
					isChecked := func() bool {
						st := getState()
						return slices.Contains(st.parentAgents, rtID) &&
							domain.ProviderAPISupportsRuntime(st.api, rtID) &&
							slices.Contains(st.effAgents, rtID)
					}
					row := ui.ButtonBase().Key("mp-scope-opt-"+key+"-"+rtID).Label(runtimeName(rtID)).
						Disabled(func() bool { return !isAllowed() }).
						Style(
							style.Width(style.Fill), style.Height(30), style.Padding(0, 8), style.Gap(8),
							style.Radius(8), style.Align(style.Center), style.Justify(style.Start),
							style.Dynamic(func() style.Attr {
								if !isAllowed() {
									return style.Of(style.Opacity(0.42), style.Cursor(style.CursorNotAllowed))
								}
								return style.Cursor(style.CursorPointer)
							}),
							glassOptionRowStyle(s.pal, isChecked),
						)
					row.Children(func() {
						nebulaCheckbox(s.pal, isChecked)
						runtimeLogo(rtID, 14)
						ui.Text(runtimeName(rtID)).Style(
							style.FontSize(12), style.FontWeight(540),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true), style.Grow(1), style.MinWidth(0),
						)
					}).OnClick(func() {
						if ui.Untrack(isAllowed) && onToggle != nil {
							onToggle(rtID)
						}
					})
				}
			})
		})
	}, ui.Placement{Side: ui.SideBottom, Align: style.Start, Offset: 6})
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

func (s *desktop) apiKeyPlaceholderFor(prov domain.CustomModelProvider) string {
	idLow := strings.ToLower(strings.TrimSpace(prov.ID))
	if idLow == "opencode" || strings.HasPrefix(idLow, "opencode-") || domain.IsOpenCodeHostURL(prov.BaseURL) {
		return "oc_sk_... or $OPENCODE_API_KEY"
	}
	return s.apiKeyPlaceholder(prov.API)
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
	s.mp.fetchedShowAll = false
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
	s.mp.providerModels.reset()
	s.mp.catalogList.reset()
	s.mp.codexList.reset()
	s.mp.loginList.reset()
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
	for _, prov := range s.settingsDraft.ModelProviders {
		if prov.ID == id && domain.ProviderSupportsOAuth(prov) {
			s.loadProviderOAuthStatus(prov.ID)
			break
		}
	}
	s.bumpMP()
}

func (s *desktop) moveModelProvider(idx, delta int) {
	list := s.settingsDraft.ModelProviders
	next := idx + delta
	if idx < 0 || idx >= len(list) || next < 0 || next >= len(list) {
		return
	}
	list[idx], list[next] = list[next], list[idx]
	s.bumpMP()
	s.bumpSettings()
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
	var protoURLs map[domain.ProviderAPI]string
	if len(pre.ProtocolURLs) > 0 {
		protoURLs = make(map[domain.ProviderAPI]string, len(pre.ProtocolURLs))
		for k, v := range pre.ProtocolURLs {
			protoURLs[k] = v
		}
	}
	prov := domain.CustomModelProvider{
		ID:           id,
		Name:         name,
		API:          pre.API,
		BaseURL:      pre.BaseURL,
		ProtocolURLs: protoURLs,
		Enabled:      true,
		Agents:       domain.NormalizeCustomProviderAgents(pre.API, pre.DefaultAgents),
		Models:       models,
	}
	s.settingsDraft.ModelProviders = append(s.settingsDraft.ModelProviders, prov)
	s.closeAddProviderWizard()
	s.selectModelProvider(prov.ID)
	s.mp.configOpen = true
	s.mp.showAPIKey = true
	s.bumpMP()
	s.bumpSettings()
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
	s.bumpSettings()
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
	s.bumpSettings()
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
	if added > 0 || updated > 0 {
		s.bumpMP()
		s.bumpSettings()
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
	s.bumpMP()
	s.bumpSettings()
}

func providerProtocolShortLabelFor(s *desktop, api domain.ProviderAPI) string {
	switch domain.NormalizeProviderAPI(api) {
	case domain.ProviderAPIMagpie:
		return s.tr("Magpie")
	case domain.ProviderAPIMulti:
		return s.tr("Multi-API")
	default:
		return providerProtocolShortLabel(api)
	}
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
	case domain.ProviderAPIMulti:
		return "Multi-API"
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
	case domain.ProviderAPIMulti:
		return "Multi"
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
	case domain.ProviderAPIMulti:
		base = "Multi-Protocol Auto Routing"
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
	case domain.ProviderAPIMulti:
		if domain.IsOpenCodeGoURL(u) {
			root := domain.OpenCodeGoRootURL(u)
			if root == "" {
				root = u
			}
			return root + "  (/openai/v1 · /anthropic/v1/messages · /google/v1beta)"
		}
		eps := domain.DeriveMultiProtocolURLs(u)
		var parts []string
		if ep := eps[domain.ProviderAPIOpenAIResponses]; ep != "" {
			parts = append(parts, "OpenAI: "+ep)
		} else if ep := eps[domain.ProviderAPIOpenAICompletions]; ep != "" {
			parts = append(parts, "OpenAI: "+ep)
		}
		if ep := eps[domain.ProviderAPIAnthropic]; ep != "" {
			parts = append(parts, "Anthropic: "+ep)
		}
		if ep := eps[domain.ProviderAPIGoogle]; ep != "" {
			parts = append(parts, "Gemini: "+ep)
		}
		if len(parts) > 0 {
			return strings.Join(parts, "  ·  ")
		}
		return u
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
