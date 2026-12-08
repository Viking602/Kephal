package ui

import (
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// --- Modular Kephal Detail Workspace for Any Custom or Preset Provider ---

func (s *desktop) resolveDraftProvider(provID string, hintIdx int) (*domain.CustomModelProvider, int, bool) {
	list := s.settingsDraft.ModelProviders
	if hintIdx >= 0 && hintIdx < len(list) && list[hintIdx].ID == provID {
		return &list[hintIdx], hintIdx, true
	}
	for i := range list {
		if list[i].ID == provID {
			return &list[i], i, true
		}
	}
	return nil, -1, false
}

func (s *desktop) settingsProviderDetailEditor(_ palette, idx int, narrow bool) {
	rx := s.rxInit()
	if idx < 0 || idx >= len(s.settingsDraft.ModelProviders) {
		return
	}
	provInit := &s.settingsDraft.ModelProviders[idx]
	provID := provInit.ID
	provInit.API = domain.NormalizeProviderAPI(provInit.API)
	provInit.Agents = domain.NormalizeCustomProviderAgents(provInit.API, provInit.Agents)

	curProv := func() (*domain.CustomModelProvider, int, bool) {
		return s.resolveDraftProvider(provID, idx)
	}
	getAPI := func() domain.ProviderAPI {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		pr, _, ok := curProv()
		if !ok {
			return domain.ProviderAPIOpenAICompletions
		}
		return domain.NormalizeProviderAPI(pr.API)
	}
	getAgents := func() []string {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		pr, _, ok := curProv()
		if !ok {
			return nil
		}
		return domain.NormalizeCustomProviderAgents(domain.NormalizeProviderAPI(pr.API), pr.Agents)
	}
	isMagpieFn := func() bool {
		return getAPI() == domain.ProviderAPIMagpie
	}
	showConfigFn := func() bool {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		pr, _, ok := curProv()
		if !ok {
			return false
		}
		return s.mp.configOpen || strings.TrimSpace(pr.BaseURL) == "" || len(pr.Models) == 0
	}

	// 1. Provider Header + Optional Config + Models Toolbar (rendered as row 0 of the
	// full-height right-pane virtualized list on desktop so cards NEVER clip at 540px).
	renderProviderHeaderAndConfig := func() {
		ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
			// 1. Compact Provider Hero Bar
			ui.Column().Key("mp-prov-hero-"+provID).Style(
				style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.BorderColor(settingsGlassCardBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
					)
				}),
			).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
				topAttrs := []style.Attr{
					style.Width(style.Fill), style.Padding(12, 14), style.Gap(10), style.Align(style.Center),
				}
				if narrow {
					topAttrs = append(topAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
				}
				ui.Row().Style(topAttrs...).Children(func() {
					ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(10), style.Align(style.Center)).Children(func() {
						ui.Dynamic(func() {
							_ = rx.mpRev.Get()
							_ = rx.settingsRev.Get()
							_ = rx.language.Get()
							pr, _, ok := curProv()
							if !ok {
								return
							}
							api := domain.NormalizeProviderAPI(pr.API)
							isMagpie := api == domain.ProviderAPIMagpie
							tone := ""
							if pr.Enabled && isMagpie {
								if st := s.magpieStatusForProvider(*pr); st != nil && st.Running && st.Error == "" {
									tone = "success"
								}
							}
							s.mpBrandTileNamed(s.palPeek(), pr.ID, pr.Name, 36, tone)

							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
								ui.Row().Style(style.Gap(5), style.Align(style.Center), style.Wrap(true)).Children(func() {
									ui.Text(pr.Name).Style(
										style.FontSize(14), style.FontWeight(660),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true), style.Ellipsis("…"),
									)
									if pr.Enabled {
										s.mpStatusDotPill(s.palPeek(), "ok", s.tr("Enabled"))
									} else {
										s.mpStatusDotPill(s.palPeek(), "muted", s.tr("Disabled"))
									}
									s.mpQuietBadge(s.palPeek(), providerProtocolShortLabelFor(s, api), false, false)
									if domain.ProviderSupportsOAuth(*pr) {
										if pr.UsesOAuth() {
											s.mpQuietBadge(s.palPeek(), "OAuth", true, false)
										} else {
											s.mpQuietBadge(s.palPeek(), s.tr("API key"), false, false)
										}
									}
								})
								ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Align(style.Center)).Children(func() {
									sub := strings.TrimSpace(pr.BaseURL)
									if sub == "" {
										sub = providerProtocolFullLabel(api)
									}
									ui.Text(sub).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(11),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
									).Selectable()
									if strings.TrimSpace(pr.BaseURL) != "" {
										action.CopyButton(pr.BaseURL, action.CopyButtonProps{Size: ltheme.Small}).Key("mp-copy-url-" + provID)
									}
								})
							})
						})
					})

					ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true), style.Wrap(true)).Children(func() {
						ui.Dynamic(func() {
							_ = rx.mpRev.Get()
							_ = rx.settingsRev.Get()
							_ = rx.language.Get()
							p := s.pal()
							pr, _, ok := curProv()
							if !ok {
								return
							}
							autoOpenConfig := strings.TrimSpace(pr.BaseURL) == "" || len(pr.Models) == 0
							showConfig := s.mp.configOpen || autoOpenConfig

							settingsGlassButton(p, "mp-test-conn-"+provID, s.tr("Test connection"), kubai.Wifi(), true, s.mp.testing, strings.TrimSpace(pr.BaseURL) == "", func() {
								if cur, _, ok := curProv(); ok {
									s.testProviderConnectionRPC(*cur, false)
									s.bumpMP()
								}
							})

							cfgLbl := s.tr("Connection")
							if showConfig && !autoOpenConfig {
								cfgLbl = s.tr("Hide config")
							}
							cfgBtn := settingsGlassButton(p, "mp-toggle-config-"+provID, cfgLbl, kubai.Settings(), true, false, autoOpenConfig, func() {
								s.mp.configOpen = !s.mp.configOpen
								s.bumpMP()
							})
							if showConfig && !autoOpenConfig {
								cfgBtn.Style(
									style.Background(p.AccentSurface),
									style.BorderWidth(1),
									style.BorderColor(p.Accent.Alpha(0.40)),
								)
							}
						})

						nebulaToggleSwitch(s.pal, "mp-prov-enabled-"+provID, s.trSig("Enable provider"), func() bool {
							_ = rx.mpRev.Get()
							_ = rx.settingsRev.Get()
							pr, _, ok := curProv()
							return ok && pr.Enabled
						}, false, func(next bool) {
							if pr, _, ok := curProv(); ok {
								pr.Enabled = next
								s.bumpMP()
								s.bumpSettings()
							}
						})

						ui.Box().Style(
							style.Width(1), style.Height(16),
							style.Background(s.palColor(func(p palette) style.Color { return p.Border })),
							style.NoShrink(true),
						)

						ui.Dynamic(func() {
							_ = rx.mpRev.Get()
							_ = rx.settingsRev.Get()
							_ = rx.language.Get()
							_, curIdx, ok := curProv()
							if !ok {
								return
							}
							provCount := len(s.settingsDraft.ModelProviders)
							if provCount > 1 {
								if curIdx > 0 {
									s.mpHeroIconAction(s.palPeek(), "mp-up-"+provID, s.tr("Move earlier"), kubai.ChevronUp(), false, func() {
										if _, ci, ok := curProv(); ok {
											s.moveModelProvider(ci, -1)
										}
									})
								}
								if curIdx < provCount-1 {
									s.mpHeroIconAction(s.palPeek(), "mp-dn-"+provID, s.tr("Move later"), kubai.ChevronDown(), false, func() {
										if _, ci, ok := curProv(); ok {
											s.moveModelProvider(ci, 1)
										}
									})
								}
							}
							s.mpHeroIconAction(s.palPeek(), "mp-prov-dup-"+provID, s.tr("Duplicate provider"), kubai.Copy(), false, func() {
								if _, ci, ok := curProv(); ok {
									s.duplicateModelProviderAt(ci)
								}
							})
							s.mpHeroIconAction(s.palPeek(), "mp-prov-del-"+provID, s.tr("Delete provider"), kubai.Trash2(), true, func() {
								if _, ci, ok := curProv(); ok {
									s.removeModelProviderAt(ci)
								}
							})
						})
					})
				})

				ui.Dynamic(func() {
					_ = rx.mpRev.Get()
					_ = rx.language.Get()
					if res := s.mp.testResult; res != nil {
						ui.Box().Style(style.Width(style.Fill), style.Padding(0, 14, 10, 14)).Children(func() {
							s.renderTestConnectionBanner(s.palPeek(), res, func() {
								s.mp.testResult = nil
								s.bumpMP()
							})
						})
					}
				})

				ui.Show(func() bool {
					return !showConfigFn() && !isMagpieFn()
				}, func() {
					ui.Dynamic(func() {
						_ = rx.mpRev.Get()
						_ = rx.settingsRev.Get()
						_ = rx.language.Get()
						pr, _, ok := curProv()
						if !ok {
							return
						}
						if domain.ProviderSupportsOAuth(*pr) && pr.UsesOAuth() {
							st := s.providerOAuthStatusFor(providerOAuthKey(*pr))
							if !st.Connected || st.NeedsAuth || st.State == app.AuthRunning || st.State == app.AuthFailed {
								ui.Box().Style(style.Width(style.Fill), style.Padding(0, 14, 10, 14)).Children(func() {
									s.renderOpenCodeOAuthPanel("mp-hero-oauth-"+provID, func() (domain.CustomModelProvider, bool) {
										if cur, _, ok := curProv(); ok {
											return *cur, true
										}
										return domain.CustomModelProvider{}, false
									}, narrow)
								})
							}
						}
						api := domain.NormalizeProviderAPI(pr.API)
						agents := domain.NormalizeCustomProviderAgents(api, pr.Agents)
						if len(agents) == 0 {
							return
						}
						ui.Row().Style(
							style.Width(style.Fill), style.Padding(8, 14), style.Gap(6), style.Align(style.Center), style.Wrap(true),
							style.BorderWidth(1, 0, 0, 0),
							s.palStyle(func(p palette) style.Attr {
								return style.Of(
									style.Background(settingsGlassTint(p, 0.26, 0.22)),
									style.BorderColor(p.BorderSubtle),
								)
							}),
						).Children(func() {
							ui.Text(s.tr("Execution agents")).Style(
								style.FontSize(11), style.FontWeight(560),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true),
							)
							for _, rt := range agents {
								s.mpQuietAgentChip(s.palPeek(), rt)
							}
							ui.Spacer()
							if domain.ProviderSupportsOAuth(*pr) && pr.UsesOAuth() {
								st := s.providerOAuthStatusFor(providerOAuthKey(*pr))
								if st.Connected && !st.NeedsAuth {
									acct := strings.TrimSpace(st.OrgName)
									if acct == "" {
										acct = strings.TrimSpace(st.Email)
									}
									if acct != "" {
										s.mpStatusDotPill(s.palPeek(), "ok", acct)
									}
								}
							}
							if len(pr.Headers) > 0 {
								s.mpQuietBadge(s.palPeek(), fmt.Sprintf("%s (%d)", s.tr("Headers"), len(pr.Headers)), false, true)
							}
							s.mpQuietBadge(s.palPeek(), pr.ID, false, true)
						})
					})
				})

				ui.Show(isMagpieFn, func() {
					s.renderMagpieGatewayStatusStrip(s.palPeek(), idx)
				})
			})

			// 2. Collapsible Connection & Protocol Configuration Card
			ui.Show(showConfigFn, func() {
				s.settingsFlatGroup(s.palPeek(), s.tr("Connection & protocol"), func() {
					protoAttrs := []style.Attr{
						style.Width(style.Fill), style.Padding(12, 14), style.Gap(12), style.Align(style.Center),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						style.BorderWidth(0, 0, 1, 0),
					}
					if narrow {
						protoAttrs = append(protoAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
					}
					ui.Row().Style(protoAttrs...).Children(func() {
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
							ui.Text(s.trSig("API protocol")).Style(
								style.FontSize(13), style.FontWeight(580),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
							ui.Text(func() string {
								_ = rx.mpRev.Get()
								_ = rx.settingsRev.Get()
								pr, _, ok := curProv()
								if !ok {
									return ""
								}
								api := domain.NormalizeProviderAPI(pr.API)
								preview := computeProviderEndpointPreview(api, pr.BaseURL)
								if preview == "" {
									return providerProtocolFullLabel(api)
								}
								return preview
							}).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(10.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true), style.Ellipsis("…"),
							)
						})
						s.renderProtocolSegmentedControl("mp-proto-"+provID, getAPI, func(nextAPI domain.ProviderAPI) {
							pr, _, ok := curProv()
							if !ok {
								return
							}
							prevAPI := domain.NormalizeProviderAPI(pr.API)
							pr.API = nextAPI
							if prevAPI != nextAPI && domain.IsMultiProtocolProviderAPI(nextAPI) {
								pr.Agents = domain.RuntimeIDsSupportingProviderAPI(nextAPI)
							} else {
								pr.Agents = domain.NormalizeCustomProviderAgents(nextAPI, pr.Agents)
							}
							for mi := range pr.Models {
								pr.Models[mi].Agents = domain.NormalizeCustomModelAgents(nextAPI, pr.Models[mi].Agents)
							}
							s.mp.newModelAgents = domain.NormalizeCustomModelAgents(nextAPI, s.mp.newModelAgents)
							curURL := strings.TrimSpace(pr.BaseURL)
							if nextAPI == domain.ProviderAPIMagpie {
								if curURL == "" || curURL == "https://api.example.com/v1" || curURL == "https://api.example.com" {
									pr.BaseURL = s.defaultMagpieBaseURL()
								}
							} else if adapted := domain.MultiProtocolBaseURLForSwitch(curURL, pr.ProtocolURLs, nextAPI); adapted != "" {
								pr.BaseURL = adapted
							}
							s.bumpMP()
							s.bumpSettings()
						})
					})

					s.renderProviderAgentsRow("mp-prov-agent-"+provID, getAPI, getAgents, narrow, func(nextAgents []string) {
						if pr, _, ok := curProv(); ok {
							api := domain.NormalizeProviderAPI(pr.API)
							pr.Agents = domain.NormalizeCustomProviderAgents(api, nextAgents)
							s.bumpMP()
							s.bumpSettings()
						}
					})

					ui.Column().Style(
						style.Width(style.Fill), style.Padding(12, 14), style.Gap(10),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						style.BorderWidth(0, 0, 1, 0),
					).Children(func() {
						nameCol := func() {
							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
								ui.Text(s.trSig("Provider name")).Style(
									style.FontSize(11.5), style.FontWeight(560),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								)
								s.mpBoundTextField("mp-name-"+provID, func() string {
									if pr, _, ok := curProv(); ok {
										return pr.Name
									}
									return ""
								}, func(v string) {
									if pr, _, ok := curProv(); ok {
										pr.Name = v
									}
								}, true, func() string { return "e.g. DeepSeek" }, false, 32)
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
						urlCol := func() {
							ui.Column().Style(style.Grow(2), style.MinWidth(0), style.Gap(4)).Children(func() {
								ui.Text(s.trSig("Base URL")).Style(
									style.FontSize(11.5), style.FontWeight(560),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								)
								s.mpBoundTextField("mp-url-"+provID, func() string {
									if pr, _, ok := curProv(); ok {
										return pr.BaseURL
									}
									return ""
								}, func(v string) {
									if pr, _, ok := curProv(); ok {
										pr.BaseURL = v
									}
								}, true, urlPlaceholder, true, 32)
							})
						}
						if narrow {
							nameCol()
							urlCol()
						} else {
							ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Start)).Children(func() {
								nameCol()
								urlCol()
							})
						}

						supportsOAuthFn := func() bool {
							_ = rx.mpRev.Get()
							_ = rx.settingsRev.Get()
							pr, _, ok := curProv()
							return ok && domain.ProviderSupportsOAuth(*pr)
						}
						getAuthModeFn := func() domain.ProviderAuthMode {
							_ = rx.mpRev.Get()
							_ = rx.settingsRev.Get()
							if pr, _, ok := curProv(); ok {
								return domain.NormalizeProviderAuthMode(pr.AuthMode)
							}
							return domain.ProviderAuthAPIKey
						}
						usesOAuthFn := func() bool {
							return supportsOAuthFn() && getAuthModeFn() == domain.ProviderAuthOAuth
						}

						ui.Show(supportsOAuthFn, func() {
							s.renderProviderAuthMethodRow("mp-detail-"+provID, getAuthModeFn, func(next domain.ProviderAuthMode) {
								if pr, _, ok := curProv(); ok {
									pr.AuthMode = next
									if next == domain.ProviderAuthOAuth {
										s.loadProviderOAuthStatus(providerOAuthKey(*pr))
									}
									s.bumpMP()
									s.bumpSettings()
								}
							}, narrow)
						})

						ui.Show(usesOAuthFn, func() {
							s.renderOpenCodeOAuthPanel("mp-detail-"+provID, func() (domain.CustomModelProvider, bool) {
								if pr, _, ok := curProv(); ok {
									return *pr, true
								}
								return domain.CustomModelProvider{}, false
							}, narrow)
						}, func() {
							ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
								ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
									ui.Text(s.trSig("API Key")).Style(
										style.FontSize(11.5), style.FontWeight(560),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true),
									)
									ui.Text(s.trSig("Supports literal key, $ENV_VAR, or leave blank for local anonymous endpoints.")).Style(
										style.FontSize(10.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
									)
								})
								ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
									isMaskedKey := func() bool {
										_ = rx.mpRev.Get()
										_ = rx.settingsRev.Get()
										pr, _, ok := curProv()
										if !ok {
											return false
										}
										kv := strings.TrimSpace(pr.APIKey)
										return !s.mp.showAPIKey && kv != "" && !strings.HasPrefix(kv, "$")
									}
									ui.Show(isMaskedKey, func() {
										maskBtn := ui.ButtonBase().Key("mp-key-mask-"+provID).Label(s.trSig("Click to edit API key")).Style(
											style.Grow(1), style.MinWidth(0), style.Height(32), style.Padding(0, 10),
											style.Radius(8), style.Align(style.Center), style.Justify(style.Start),
											style.Cursor(style.CursorPointer), style.BorderWidth(1),
											s.palStyle(func(p palette) style.Attr {
												return style.Of(
													style.Background(settingsGlassControlBg(p, false)),
													style.BorderColor(p.Border),
													style.Hover(
														style.Background(settingsGlassControlBg(p, true)),
														style.BorderColor(p.BorderStrong),
													),
													p.TransitionAttr,
												)
											}),
										)
										maskBtn.Children(func() {
											ui.Text(func() string {
												_ = rx.mpRev.Get()
												_ = rx.settingsRev.Get()
												if pr, _, ok := curProv(); ok {
													return maskSecretKey(strings.TrimSpace(pr.APIKey))
												}
												return ""
											}).Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontSize(11.5),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
												style.SingleLine(true),
											)
										}).OnClick(func() {
											s.mp.showAPIKey = true
											s.bumpMP()
										})
									}, func() {
										ui.Box().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
											s.mpBoundTextField("mp-key-"+provID, func() string {
												if pr, _, ok := curProv(); ok {
													return pr.APIKey
												}
												return ""
											}, func(v string) {
												if pr, _, ok := curProv(); ok {
													pr.APIKey = v
													if strings.TrimSpace(v) != "" && !strings.HasPrefix(strings.TrimSpace(v), "$") {
														s.mp.showAPIKey = true
													}
												}
											}, true, func() string {
												_ = rx.mpRev.Get()
												_ = rx.settingsRev.Get()
												_ = rx.language.Get()
												if pr, _, ok := curProv(); ok {
													return s.apiKeyPlaceholderFor(*pr)
												}
												return s.apiKeyPlaceholder(domain.ProviderAPIOpenAICompletions)
											}, true, 32)
										})
									})

									ui.Dynamic(func() {
										_ = rx.mpRev.Get()
										_ = rx.language.Get()
										eyeLbl := s.tr("Show key")
										if s.mp.showAPIKey {
											eyeLbl = s.tr("Hide key")
										}
										settingsGlassButton(s.pal(), "mp-key-eye-"+provID, eyeLbl, kubai.Eye(), false, false, false, func() {
											s.mp.showAPIKey = !s.mp.showAPIKey
											s.bumpMP()
										})
									})
								})
							})
						})
					})

					s.renderCustomHeadersRow("mp-hdr-"+provID, func() map[string]string {
						if pr, _, ok := curProv(); ok {
							return pr.Headers
						}
						return nil
					}, func(m map[string]string) {
						if pr, _, ok := curProv(); ok {
							pr.Headers = m
						}
					}, true, &s.mp.headersOpen, &s.mp.newHeaderKey, &s.mp.newHeaderVal)

					// Codex Responses API tool-image compatibility selector (shown for Codex Responses providers).
					showCodexToolImgCompat := func() bool {
						_ = rx.mpRev.Get()
						_ = rx.settingsRev.Get()
						pr, _, ok := curProv()
						if !ok {
							return false
						}
						norm := pr.Clone()
						if !norm.SupportsRuntime("codex") {
							return false
						}
						effAPI, _, ok := domain.ResolveProviderEndpointForRuntime(norm, "codex")
						return ok && effAPI == domain.ProviderAPIOpenAIResponses
					}
					ui.Show(showCodexToolImgCompat, func() {
						ui.Column().Style(
							style.Width(style.Fill), style.Gap(6), style.Padding(10, 0, 0, 0),
							style.BorderWidth(1, 0, 0, 0),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						).Children(func() {
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(12), style.Wrap(narrow)).Children(func() {
								ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
									ui.Text(s.trSig("Codex image tool output")).Style(
										style.FontSize(12), style.FontWeight(580),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									)
									ui.Text(s.trSig("Lift view_image tool outputs into a user image message for Responses gateways (like OpenCode Go) that require string function_call_output.")).Style(
										style.FontSize(11), style.LineHeight(1.4),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									)
								})
								ui.Dynamic(func() {
									_ = rx.language.Get()
									settingsGlassSegmented(
										s.pal,
										"mp-codex-tool-img-compat-"+provID,
										[]string{
											s.tr("Auto"),
											s.tr("User image"),
											s.tr("Native"),
										},
										func() int {
											_ = rx.mpRev.Get()
											_ = rx.settingsRev.Get()
											if pr, _, ok := curProv(); ok {
												switch domain.NormalizeCodexToolImageCompat(pr.CodexToolImageCompat) {
												case domain.CodexToolImageCompatUserMessage:
													return 1
												case domain.CodexToolImageCompatNative:
													return 2
												}
											}
											return 0
										},
										func(sel int) {
											pr, _, ok := curProv()
											if !ok {
												return
											}
											switch sel {
											case 1:
												pr.CodexToolImageCompat = domain.CodexToolImageCompatUserMessage
											case 2:
												pr.CodexToolImageCompat = domain.CodexToolImageCompatNative
											default:
												pr.CodexToolImageCompat = domain.CodexToolImageCompatAuto
											}
											s.bumpMP()
											s.bumpSettings()
										},
									)
								})
							})
						})
					})
				})
			})
		})
	}

	// 3. Full-height Model Cards Workspace (integrating header + config + virtualized card grid)
	s.settingsProviderModelsSection(s.palPeek(), idx, narrow, renderProviderHeaderAndConfig)
}

func (s *desktop) mpHeroIconAction(_ palette, key, label string, icon *ui.SVG, danger bool, onClick func()) {
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Width(26), style.Height(26), style.Radius(6),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		style.Cursor(style.CursorPointer), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			if danger {
				return style.Of(
					style.BorderColor(style.Transparent),
					style.TextColor(p.IconMuted),
					style.Hover(
						style.Background(p.DangerSurface),
						style.BorderColor(p.Danger.Alpha(0.32)),
						style.TextColor(p.Danger),
					),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.BorderColor(style.Transparent),
				style.TextColor(p.IconMuted),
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
		ui.Icon(icon).Style(style.FontSize(13.5))
	}).OnClick(onClick)
	overlay.Tooltip(btn, label, overlay.TooltipProps{})
}

func (s *desktop) renderMagpieGatewayStatusStrip(_ palette, idx int) {
	rx := s.rxInit()
	if idx < 0 || idx >= len(s.settingsDraft.ModelProviders) {
		return
	}
	provID := s.settingsDraft.ModelProviders[idx].ID

	ui.Column().Key("mp-magpie-hub-"+provID).Style(
		style.Width(style.Fill), style.Padding(10, 16), style.Gap(6),
		style.BorderWidth(1, 0, 0, 0),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.Background(settingsGlassTint(p, 0.28, 0.24)),
				style.BorderColor(p.BorderSubtle),
			)
		}),
	).Children(func() {
		ui.Dynamic(func() {
			_ = rx.mpRev.Get()
			_ = rx.settingsRev.Get()
			_ = rx.language.Get()
			p := s.pal()
			pr, curIdx, ok := s.resolveDraftProvider(provID, idx)
			if !ok {
				return
			}
			prov := *pr
			st := s.magpieStatusForProvider(prov)
			running := st != nil && st.Running && st.Error == ""

			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Wrap(true)).Children(func() {
				ui.Text(s.tr("Magpie Multi-Protocol Gateway")).Style(
					style.FontSize(11.5), style.FontWeight(600),
					style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
					style.SingleLine(true),
				)
				switch {
				case running:
					lbl := s.tr("Running")
					if st.Version != "" {
						lbl = fmt.Sprintf("%s · v%s", s.tr("Running"), st.Version)
					}
					s.mpStatusDotPill(p, "ok", lbl)
				case s.mp.magpieSyncing || (st == nil && s.mp.magpieDetecting):
					s.mpStatusDotPill(p, "accent", s.tr("Probing"))
				default:
					s.mpStatusDotPill(p, "muted", s.tr("Not running"))
				}
				if running {
					var meta []string
					if st.ModelCount > 0 {
						meta = append(meta, fmt.Sprintf(s.tr("%d models"), st.ModelCount))
					}
					if st.GroupCount > 0 {
						meta = append(meta, fmt.Sprintf(s.tr("%d groups"), st.GroupCount))
					}
					if st.QuotaCount > 0 {
						meta = append(meta, fmt.Sprintf(s.tr("%d pooled accounts"), st.QuotaCount))
					}
					if st.LatencyMs > 0 {
						meta = append(meta, fmt.Sprintf("%dms", st.LatencyMs))
					}
					if len(meta) > 0 {
						ui.Text(strings.Join(meta, " · ")).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontFeatures("tnum"), style.FontSize(11),
							style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextMuted })),
							style.SingleLine(true),
						)
					}
				}
				ui.Spacer()
				settingsGlassButton(p, "mp-magpie-sync-"+prov.ID, s.tr("Sync Magpie"), kubai.RefreshCw(), true, s.mp.magpieSyncing, strings.TrimSpace(prov.BaseURL) == "", func() {
					s.syncMagpieProviderModels(curIdx)
					s.bumpMP()
				})
			})

			agents := domain.NormalizeCustomProviderAgents(domain.ProviderAPIMagpie, prov.Agents)
			if len(agents) > 0 {
				ui.Row().Style(style.Width(style.Fill), style.Gap(12), style.Wrap(true), style.Align(style.Center)).Children(func() {
					for _, rtID := range agents {
						effAPI, effURL, resolved := domain.ResolveProviderEndpointForRuntime(prov, rtID)
						if !resolved {
							continue
						}
						routeDesc := fmt.Sprintf("%s → %s (%s)", runtimeShortName(rtID), providerProtocolCompactLabel(effAPI), compactURLPath(effURL))
						if rtID == "pi" || rtID == "dim" {
							routeDesc = fmt.Sprintf("%s → Responses / Anthropic", runtimeShortName(rtID))
						}
						ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							runtimeLogo(rtID, 12)
							ui.Text(routeDesc).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(10.5),
								style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
								style.SingleLine(true),
							)
						})
					}
				})
			}
		})
	})
}

func (s *desktop) magpieStatusForProvider(prov domain.CustomModelProvider) *app.MagpieStatus {
	root := domain.MagpieBaseRootURL(prov.BaseURL)
	if status, ok := s.mp.magpieProviderStatus[prov.ID]; ok &&
		strings.EqualFold(domain.MagpieBaseRootURL(status.BaseURL), root) {
		return &status
	}
	if status := s.mp.magpieStatus; status != nil && strings.EqualFold(domain.MagpieBaseRootURL(status.BaseURL), root) {
		return status
	}
	return nil
}

func compactURLPath(raw string) string {
	u := strings.TrimRight(strings.TrimSpace(raw), "/")
	if idx := strings.Index(u, "://"); idx >= 0 {
		rest := u[idx+3:]
		if slash := strings.IndexByte(rest, '/'); slash >= 0 {
			return rest[slash:]
		}
		return "/"
	}
	return u
}

func (s *desktop) renderCustomHeadersRow(
	keyPrefix string,
	getHeaders func() map[string]string,
	setHeaders func(map[string]string),
	bumpSettings bool,
	openPtr *bool,
	newKeyPtr, newValPtr *string,
) {
	rx := s.rxInit()
	isOpenFn := func() bool {
		_ = rx.mpRev.Get()
		return openPtr != nil && *openPtr
	}
	hdrCountFn := func() int {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		if getHeaders == nil {
			return 0
		}
		return len(getHeaders())
	}
	lblFn := func() string {
		_ = rx.language.Get()
		lbl := s.tr("Custom HTTP headers")
		if n := hdrCountFn(); n > 0 {
			return fmt.Sprintf("%s (%d)", lbl, n)
		}
		return lbl
	}

	prog := s.animatedDisclosureProgress(isOpenFn, s.reduceMotion)

	ui.Column().Key(keyPrefix+"-wrap").Style(style.Width(style.Fill), style.Padding(10, 16, 12, 16), style.Gap(0)).Children(func() {
		hdr := ui.ButtonBase().Key(keyPrefix+"-toggle").Label(lblFn).
			Expanded(isOpenFn).Style(
			style.Width(style.Fill), style.Height(30), style.Gap(7),
			style.Justify(style.Start), style.Align(style.Center), style.Cursor(style.CursorPointer),
		)
		hdr.Children(func() {
			ui.Icon(kubai.ChevronRight()).Style(
				style.FontSize(13.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
				style.NoShrink(true),
				ui.LivePose(func() style.Transform {
					return style.Transform{Rotate: 90 * prog.Get()}
				}),
			)
			ui.Text(lblFn).Style(
				style.FontSize(13), style.FontWeight(560),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.Grow(1), style.MinWidth(0),
			)
			ui.Show(func() bool { return hdrCountFn() > 0 }, func() {
				ui.Text(func() string { return strconv.Itoa(hdrCountFn()) }).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontFeatures("tnum"), style.FontSize(11.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					style.SingleLine(true),
				)
			}, func() {
				ui.Text(s.trSig("Optional")).Style(
					style.FontSize(11.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
			})
		}).OnClick(func() {
			if openPtr != nil {
				*openPtr = !*openPtr
				s.bumpMP()
			}
		})

		s.animatedDisclosureBody(keyPrefix+"-body", isOpenFn, prog, func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(10, 0, 2, 20), style.Gap(8)).Children(func() {
				ui.Dynamic(func() {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					_ = rx.language.Get()
					var hdrs map[string]string
					if getHeaders != nil {
						hdrs = getHeaders()
					}
					if len(hdrs) == 0 {
						return
					}
					keys := make([]string, 0, len(hdrs))
					for k := range hdrs {
						keys = append(keys, k)
					}
					sort.Strings(keys)
					ui.Column().Style(
						style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
						style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(
								style.Background(settingsGlassTint(p, 0.36, 0.28)),
								style.BorderColor(p.BorderSubtle),
							)
						}),
					).Children(func() {
						codeFont := func() string { return s.pal().CodeFont }
						for i, hk := range keys {
							k := hk
							v := hdrs[k]
							rowAttrs := []style.Attr{
								style.Width(style.Fill), style.Padding(7, 10), style.Gap(8), style.Align(style.Center),
							}
							if i+1 < len(keys) {
								rowAttrs = append(rowAttrs,
									style.BorderWidth(0, 0, 1, 0),
									style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
								)
							}
							ui.Row().Key(keyPrefix + "-row-" + k).Style(rowAttrs...).Children(func() {
								ui.Text(k).Style(
									style.Font(codeFont), style.FontSize(11.5), style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true), style.NoShrink(true),
								)
								ui.Text(":").Style(
									style.Font(codeFont), style.FontSize(11.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.NoShrink(true),
								)
								ui.Text(v).Style(
									style.Font(codeFont), style.FontSize(11.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
								)
								rm := ui.ButtonBase().Key(keyPrefix+"-rm-"+k).Label(s.trSig("Remove")).Style(
									style.Width(22), style.Height(22), style.Radius(6),
									style.Align(style.Center), style.Justify(style.Center),
									style.Cursor(style.CursorPointer),
									s.palStyle(func(p palette) style.Attr {
										return style.Of(
											style.TextColor(p.IconMuted),
											style.Hover(
												style.Background(p.DangerSurface),
												style.TextColor(p.Danger),
											),
											p.TransitionAttr,
										)
									}),
								)
								rm.Children(func() {
									ui.Icon(kubai.X()).Style(style.FontSize(11.5))
								}).OnClick(func() {
									if getHeaders == nil || setHeaders == nil {
										return
									}
									cur := getHeaders()
									if cur == nil {
										return
									}
									delete(cur, k)
									if len(cur) == 0 {
										setHeaders(nil)
									} else {
										setHeaders(cur)
									}
									s.bumpMP()
									if bumpSettings {
										s.bumpSettings()
									}
								})
							})
						}
					})
				})

				ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
					ui.Box().Style(style.Grow(1), style.MinWidth(120)).Children(func() {
						s.mpBoundTextField(keyPrefix+"-nk", func() string {
							if newKeyPtr != nil {
								return *newKeyPtr
							}
							return ""
						}, func(v string) {
							if newKeyPtr != nil {
								*newKeyPtr = v
							}
						}, false, s.trSig("Header name (e.g. X-Title)"), true, 32)
					})
					ui.Box().Style(style.Grow(2), style.MinWidth(140)).Children(func() {
						s.mpBoundTextField(keyPrefix+"-nv", func() string {
							if newValPtr != nil {
								return *newValPtr
							}
							return ""
						}, func(v string) {
							if newValPtr != nil {
								*newValPtr = v
							}
						}, false, s.trSig("Header value"), true, 32)
					})
					ui.Dynamic(func() {
						_ = rx.mpRev.Get()
						_ = rx.language.Get()
						canAdd := newKeyPtr != nil && newValPtr != nil &&
							strings.TrimSpace(*newKeyPtr) != "" && strings.TrimSpace(*newValPtr) != ""
						settingsGlassButton(s.pal(), keyPrefix+"-add", s.tr("Add"), kubai.Plus(), false, false, !canAdd, func() {
							if newKeyPtr == nil || newValPtr == nil || getHeaders == nil || setHeaders == nil {
								return
							}
							kk := strings.TrimSpace(*newKeyPtr)
							vv := strings.TrimSpace(*newValPtr)
							if kk == "" || vv == "" {
								return
							}
							cur := getHeaders()
							if cur == nil {
								cur = map[string]string{}
							}
							cur[kk] = vv
							setHeaders(cur)
							*newKeyPtr = ""
							*newValPtr = ""
							s.bumpMP()
							if bumpSettings {
								s.bumpSettings()
							}
						})
					})
				})
			})
		})
	})
}

func (s *desktop) renderProtocolSegmentedControl(keyPrefix string, getAPI func() domain.ProviderAPI, onChange func(domain.ProviderAPI)) {
	rx := s.rxInit()
	protoOrder := []domain.ProviderAPI{
		domain.ProviderAPIMulti,
		domain.ProviderAPIOpenAICompletions,
		domain.ProviderAPIOpenAIResponses,
		domain.ProviderAPIAnthropic,
		domain.ProviderAPIGoogle,
		domain.ProviderAPIMagpie,
	}
	selectedIdxFn := func() int {
		api := getAPI()
		for i, pa := range protoOrder {
			if pa == api {
				return i
			}
		}
		return 0
	}

	ui.Dynamic(func() {
		_ = rx.language.Get()
		protoLabels := []string{s.tr("Multi-API"), "OpenAI Chat", "Responses", "Anthropic", "Gemini", s.tr("Magpie")}
		sig := ui.NewSignal(ui.Untrack(selectedIdxFn))
		ui.Watch(selectedIdxFn, func(v, _ int) {
			if sig.Peek() != v {
				sig.Set(v)
			}
		})
		track := glassSegmented(s.pal, keyPrefix, sig, protoLabels).Style(style.Wrap(true))
		track.OnChange(func() {
			if onChange != nil {
				idx := sig.Peek()
				if idx >= 0 && idx < len(protoOrder) {
					onChange(protoOrder[idx])
				}
			}
		})
	})
}

func (s *desktop) renderProviderAgentsRow(
	keyPrefix string,
	getAPI func() domain.ProviderAPI,
	getAgents func() []string,
	narrow bool,
	onUpdate func([]string),
) {
	rx := s.rxInit()
	eligible := domain.CustomProviderRuntimes()

	rowAttrs := []style.Attr{
		style.Width(style.Fill), style.Padding(13, 16), style.Gap(14), style.Align(style.Center),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
		style.BorderWidth(0, 0, 1, 0),
	}
	if narrow {
		rowAttrs = append(rowAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
	}
	ui.Row().Style(rowAttrs...).Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
			ui.Text(s.trSig("Execution agents")).Style(
				style.FontSize(13), style.FontWeight(580),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Text(func() string {
				_ = rx.language.Get()
				supportingCount := len(domain.RuntimesSupportingProviderAPI(getAPI()))
				return fmt.Sprintf(s.tr("%d compatible agents"), supportingCount)
			}).Style(
				style.FontSize(11.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			)
		})
		ui.Row().Style(style.Gap(6), style.Wrap(true), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			for _, desc := range eligible {
				rtID := desc.ID
				capInfo := desc.Capabilities.CustomProviders
				isSupported := func() bool {
					return domain.ProviderAPISupportsRuntime(getAPI(), rtID)
				}
				isSelected := func() bool {
					return isSupported() && slices.Contains(getAgents(), rtID)
				}
				isDisabled := func() bool {
					return !isSupported()
				}
				s.renderAgentSelectChip(s.palPeek(), keyPrefix+"-"+rtID, rtID, capInfo, isSelected, isDisabled, func() {
					cur := slices.Clone(ui.Untrack(getAgents))
					if slices.Contains(cur, rtID) {
						if len(cur) > 1 {
							cur = slices.DeleteFunc(cur, func(v string) bool { return v == rtID })
						}
					} else {
						cur = append(cur, rtID)
					}
					if onUpdate != nil {
						onUpdate(cur)
					}
				})
			}
		})
	})
}

func (s *desktop) renderTestConnectionBanner(_ palette, res *app.TestProviderConnectionResult, onDismiss func()) {
	if res == nil {
		return
	}
	msg := res.Error
	if res.OK {
		msg = fmt.Sprintf(s.tr("Connection verified · %dms · %d models found"), res.LatencyMs, res.ModelCount)
		if res.Version != "" {
			msg = fmt.Sprintf("Magpie v%s · %s", res.Version, msg)
		}
		if res.GroupCount > 0 {
			msg += fmt.Sprintf(" (%s)", fmt.Sprintf(s.tr("%d groups"), res.GroupCount))
		}
	}
	bannerColors := func(p palette) (bg, bd, fg style.Color) {
		if res.OK {
			return p.SuccessSurface, p.Success.Alpha(0.32), p.Success
		}
		return p.DangerSurface, p.Danger.Alpha(0.30), p.Danger
	}
	ui.Row().Style(
		style.Width(style.Fill), style.Padding(9, 12), style.Gap(8), style.Radius(radiusControl),
		style.Align(style.Center), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, bd, fg := bannerColors(p)
			return style.Of(style.Background(bg), style.BorderColor(bd), style.TextColor(fg))
		}),
	).Children(func() {
		if res.OK {
			ui.Icon(kubai.Check()).Style(style.FontSize(13), style.NoShrink(true))
		}
		ui.Text(msg).Style(style.FontSize(12), style.FontWeight(540), style.Grow(1), style.MinWidth(0))
		if onDismiss != nil {
			x := ui.ButtonBase().Key("mp-test-banner-x").Label(s.trSig("Close")).Style(
				style.Width(20), style.Height(20), style.Radius(5),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
				style.Cursor(style.CursorPointer),
			)
			x.Children(func() {
				ui.Icon(kubai.X()).Style(style.FontSize(11))
			}).OnClick(onDismiss)
		}
	})
}

type mpProvListRow struct {
	key      string
	isHeader bool
	rowIdx   int
	cols     int
	count    int
	mIdx0    int
	mIdx1    int
	mID0     string
	mID1     string
}

type mpScopeKey struct {
	enabled int
	groups  int
	lang    string
}

func (s *desktop) settingsProviderModelsSection(_ palette, idx int, narrow bool, renderTop func()) {
	rx := s.rxInit()
	if idx < 0 || idx >= len(s.settingsDraft.ModelProviders) {
		return
	}
	provID := s.settingsDraft.ModelProviders[idx].ID
	eligible := domain.CustomProviderRuntimes()

	curProv := func() (*domain.CustomModelProvider, int, bool) {
		return s.resolveDraftProvider(provID, idx)
	}

	computeStats := func() (total, enabledModels, groupCount int, hasSpeed bool, visible []int) {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		pr, _, ok := curProv()
		if !ok {
			return 0, 0, 0, false, nil
		}
		api := domain.NormalizeProviderAPI(pr.API)
		total = len(pr.Models)
		mq := strings.ToLower(strings.TrimSpace(s.mp.modelFilter))
		for i, m := range pr.Models {
			if m.Enabled {
				enabledModels++
			}
			if m.IsRoutingGroup() {
				groupCount++
			}
			caps := m.ResolveCapabilities(api)
			if caps.HasFastTier || caps.HasUltrafast {
				hasSpeed = true
			}
			if (s.mp.modelScope == "enabled" && !m.Enabled) || (s.mp.modelScope == "groups" && !m.IsRoutingGroup()) {
				continue
			}
			if !mpCapabilityMatchesFilter(caps, s.mp.capFilter) {
				continue
			}
			if modelCatalogMatches(mq, m.ID, m.Name, m.OwnedBy) {
				visible = append(visible, i)
			}
		}
		return total, enabledModels, groupCount, hasSpeed, visible
	}

	modelFilterSig := s.mpBoundStringSignal(
		func() string { return s.mp.modelFilter },
		func(v string) { s.mp.modelFilter = v },
	)

	scopeKeyMemo := ui.NewMemo(func() mpScopeKey {
		_, enabledModels, groupCount, _, _ := computeStats()
		return mpScopeKey{enabled: enabledModels, groups: groupCount, lang: rx.language.Get()}
	})

	renderModelsHeader := func() {
		ui.Column().Key("mp-models-section-"+provID).Style(style.Width(style.Fill), style.Gap(9), style.Padding(0, 0, 9, 0)).Children(func() {
			if renderTop != nil {
				renderTop()
			}

			// Models Section Header + Actions
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(7), style.Wrap(true), style.Padding(2, 2, 0, 2)).Children(func() {
				ui.Text(func() string {
					_ = rx.language.Get()
					total, enabledModels, _, _, _ := computeStats()
					return fmt.Sprintf("%s (%d/%d)", s.tr("Models"), enabledModels, total)
				}).Style(
					style.FontSize(11.5), style.FontWeight(620),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
				ui.Spacer()
				ui.Dynamic(func() {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					_ = rx.language.Get()
					p := s.pal()
					pr, _, ok := curProv()
					if !ok {
						return
					}
					total, enabledModels, _, _, _ := computeStats()
					if total >= 2 {
						allOn := enabledModels == total
						bulkLbl := s.tr("Enable all")
						if allOn {
							bulkLbl = s.tr("Disable all")
						}
						settingsGlassButton(p, "mp-bulk-toggle-"+provID, bulkLbl, nil, false, false, false, func() {
							if cur, _, ok := curProv(); ok {
								next := !allOn
								for mi := range cur.Models {
									cur.Models[mi].Enabled = next
								}
								s.bumpMP()
								s.bumpSettings()
							}
						})
					}
					manLbl := s.tr("Add manually")
					if s.mp.manualAddOpen {
						manLbl = s.tr("Hide manual form")
					}
					settingsGlassButton(p, "mp-toggle-manual-"+provID, manLbl, kubai.Plus(), false, false, false, func() {
						s.mp.manualAddOpen = !s.mp.manualAddOpen
						if s.mp.manualAddOpen && s.mp.newModelID == "" {
							s.mp.newModelTools = true
						}
						s.bumpMP()
					})
					settingsGlassButton(p, "mp-fetch-models-"+provID, s.tr("Fetch models"), kubai.Download(), true, s.mp.fetching, strings.TrimSpace(pr.BaseURL) == "", func() {
						if cur, _, ok := curProv(); ok {
							s.mp.fetchedShowAll = false
							s.fetchRemoteProviderModels(*cur)
							s.bumpMP()
						}
					})
				})
			})

			ui.Show(func() bool {
				_ = rx.mpRev.Get()
				return s.mp.fetchErr != ""
			}, func() {
				ui.Row().Style(
					style.Width(style.Fill), style.Padding(8, 12), style.Gap(8), style.Radius(radiusControl),
					style.Align(style.Center), style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(p.DangerSurface),
							style.BorderColor(p.Danger.Alpha(0.30)),
							style.TextColor(p.Danger),
						)
					}),
				).Children(func() {
					ui.Text(func() string {
						_ = rx.mpRev.Get()
						return s.mp.fetchErr
					}).Style(style.FontSize(11.5), style.Grow(1), style.MinWidth(0))
					dismiss := ui.ButtonBase().Key("mp-fetch-err-x").Label(s.trSig("Close")).Style(
						style.Width(20), style.Height(20), style.Radius(5),
						style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
					)
					dismiss.Children(func() {
						ui.Icon(kubai.X()).Style(style.FontSize(11))
					}).OnClick(func() {
						s.mp.fetchErr = ""
						s.bumpMP()
					})
				})
			})

			ui.Show(func() bool {
				_ = rx.mpRev.Get()
				return len(s.mp.fetched) > 0
			}, func() {
				s.renderFetchedModelsDrawer(s.palPeek(), idx)
			})

			ui.Show(func() bool {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				pr, _, ok := curProv()
				return ok && (s.mp.manualAddOpen || len(pr.Models) == 0)
			}, func() {
				ui.Column().Key("mp-add-model-box-"+provID).Style(
					style.Width(style.Fill), style.Padding(12, 14), style.Gap(9), style.Radius(12),
					style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.BorderColor(settingsGlassCardBorder(p)),
							style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
						)
					}),
				).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
						ui.Icon(kubai.Plus()).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
							style.NoShrink(true),
						)
						ui.Text(s.trSig("Add model manually")).Style(
							style.FontSize(12), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					})
					idField := func() {
						ui.Box().Style(style.Grow(2), style.MinWidth(135)).Children(func() {
							s.mpBoundTextField("mp-new-mid-"+provID,
								func() string { return s.mp.newModelID },
								func(v string) { s.mp.newModelID = v },
								false, s.trSig("Model ID (e.g. deepseek-chat)"), true, 30)
						})
					}
					nameField := func() {
						ui.Box().Style(style.Grow(2), style.MinWidth(120)).Children(func() {
							s.mpBoundTextField("mp-new-mname-"+provID,
								func() string { return s.mp.newModelName },
								func(v string) { s.mp.newModelName = v },
								false, s.trSig("Display name (optional)"), false, 30)
						})
					}
					ctxField := func() {
						ui.Box().Style(style.Width(116)).Children(func() {
							s.mpBoundTextField("mp-new-mctx-"+provID,
								func() string { return s.mp.newModelCtx },
								func(v string) { s.mp.newModelCtx = v },
								false, s.trSig("Context (e.g. 128000)"), true, 30)
						})
					}
					maxField := func() {
						ui.Box().Style(style.Width(120)).Children(func() {
							s.mpBoundTextField("mp-new-mmax-"+provID,
								func() string { return s.mp.newModelMaxTok },
								func(v string) { s.mp.newModelMaxTok = v },
								false, s.trSig("Max output (e.g. 16384)"), true, 30)
						})
					}
					if narrow {
						idField()
						nameField()
						ui.Row().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
							ctxField()
							maxField()
						})
					} else {
						ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center)).Children(func() {
							idField()
							nameField()
							ctxField()
							maxField()
						})
					}

					ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Wrap(true), style.Align(style.Center)).Children(func() {
						s.renderSmallIconTogglePill(s.palPeek(), "mp-new-reason-"+provID, s.trSig("Reasoning"), kubai.Brain(), func() bool {
							_ = rx.mpRev.Get()
							return s.mp.newModelReason
						}, func() {
							s.mp.newModelReason = !s.mp.newModelReason
							s.bumpMP()
						})
						s.renderSmallIconTogglePill(s.palPeek(), "mp-new-vision-"+provID, s.trSig("Vision"), kubai.Eye(), func() bool {
							_ = rx.mpRev.Get()
							return s.mp.newModelVision
						}, func() {
							s.mp.newModelVision = !s.mp.newModelVision
							s.bumpMP()
						})
						s.renderSmallIconTogglePill(s.palPeek(), "mp-new-tools-"+provID, s.trSig("Tool calling"), kubai.Wrench(), func() bool {
							_ = rx.mpRev.Get()
							return s.mp.newModelTools
						}, func() {
							s.mp.newModelTools = !s.mp.newModelTools
							s.bumpMP()
						})
						ui.Box().Style(
							style.Width(1), style.Height(15),
							style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
							style.NoShrink(true),
						)
						ui.Text(s.trSig("Agents:")).Style(
							style.FontSize(10.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true),
						)
						for _, desc := range eligible {
							rtID := desc.ID
							capInfo := desc.Capabilities.CustomProviders
							isAllowed := func() bool {
								_ = rx.mpRev.Get()
								_ = rx.settingsRev.Get()
								pr, _, ok := curProv()
								if !ok {
									return false
								}
								api := domain.NormalizeProviderAPI(pr.API)
								parentAgents := domain.NormalizeCustomProviderAgents(api, pr.Agents)
								return slices.Contains(parentAgents, rtID) && domain.ProviderAPISupportsRuntime(api, rtID)
							}
							isSelected := func() bool {
								if !isAllowed() {
									return false
								}
								pr, _, ok := curProv()
								if !ok {
									return false
								}
								api := domain.NormalizeProviderAPI(pr.API)
								parentAgents := domain.NormalizeCustomProviderAgents(api, pr.Agents)
								eff := s.mp.newModelAgents
								if len(eff) == 0 {
									eff = parentAgents
								}
								return slices.Contains(eff, rtID)
							}
							s.renderAgentSelectChip(s.palPeek(), "mp-new-agent-"+provID+"-"+rtID, rtID, capInfo, isSelected, func() bool { return !isAllowed() }, func() {
								pr, _, ok := curProv()
								if !ok {
									return
								}
								api := domain.NormalizeProviderAPI(pr.API)
								parentAgents := domain.NormalizeCustomProviderAgents(api, pr.Agents)
								eff := s.mp.newModelAgents
								if len(eff) == 0 {
									eff = parentAgents
								}
								s.mp.newModelAgents = toggleAgentInOverride(api, eff, rtID)
								s.bumpMP()
							})
						}
						ui.Spacer()
						lobeBtn(s.pal, "mp-add-model-submit-"+provID, s.trSig("Add model"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Plus(),
							DisabledFn: func() bool {
								_ = rx.mpRev.Get()
								return strings.TrimSpace(s.mp.newModelID) == ""
							},
						}).OnClick(func() {
							if _, ci, ok := curProv(); ok {
								s.commitManualModelAdd(ci)
							}
						})
					})
				})
			})

			ui.Show(func() bool {
				total, _, _, _, _ := computeStats()
				return total == 0
			}, func() {
				s.settingsFlatGroup(s.palPeek(), "", func() {
					nebulaEmptyState(s.pal, kubai.Layers(),
						s.trSig("No models available"),
						s.trSig("Fetch models from the provider endpoint or add a model manually above."),
						"", nil)
				})
			})

			// Compact Search + Scope + Capability Filter Toolbar (shown when provider has models)
			ui.Show(func() bool {
				total, _, _, _, _ := computeStats()
				return total > 0
			}, func() {
				renderScope := func() {
					ui.Dynamic(func() {
						sk := scopeKeyMemo.Get()
						scopeLabels := []string{
							s.tr("All"),
							fmt.Sprintf(s.tr("%d enabled"), sk.enabled),
						}
						scopeVals := []string{"", "enabled"}
						if sk.groups > 0 {
							scopeLabels = append(scopeLabels, fmt.Sprintf("%s (%d)", s.tr("Groups"), sk.groups))
							scopeVals = append(scopeVals, "groups")
						}
						settingsGlassSegmented(s.pal, "mp-scope-"+provID, scopeLabels, func() int {
							_ = rx.mpRev.Get()
							for si, sv := range scopeVals {
								if s.mp.modelScope == sv {
									return si
								}
							}
							return 0
						}, func(nextIdx int) {
							if nextIdx >= 0 && nextIdx < len(scopeVals) {
								s.mp.modelScope = scopeVals[nextIdx]
								s.bumpMP()
							}
						})
					})
				}

				showSearchFn := func() bool {
					total, _, _, _, _ := computeStats()
					return total >= 3 || strings.TrimSpace(s.mp.modelFilter) != ""
				}
				showScopeFn := func() bool {
					total, _, _, _, _ := computeStats()
					return total >= 2
				}
				hasSpeedFn := func() bool {
					_, _, _, hasSpeed, _ := computeStats()
					return hasSpeed
				}

				ui.Show(showSearchFn, func() {
					ui.Column().Style(style.Width(style.Fill), style.Gap(9)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
							ui.Box().Style(style.Grow(1), style.MinWidth(170)).Children(func() {
								s.glassSearchInput("mp-model-filter-"+provID, modelFilterSig, s.trSig("Search models…"), 30)
							})
							ui.Show(showScopeFn, renderScope)
						})
						s.mpCapabilityFilterBarReactive("mp-prov-"+provID, &s.mp.capFilter, hasSpeedFn)
					})
				}, func() {
					ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
						s.mpCapabilityFilterBarReactive("mp-prov-"+provID, &s.mp.capFilter, hasSpeedFn)
						ui.Show(showScopeFn, func() {
							ui.Spacer()
							renderScope()
						})
					})
				})

				ui.Show(func() bool {
					total, _, _, _, visible := computeStats()
					return total > 0 && len(visible) == 0
				}, func() {
					s.settingsFlatGroup(s.palPeek(), "", func() {
						nebulaEmptyState(s.pal, kubai.Search(), s.trSig("No matching models"), "", "", nil)
					})
				})
			})
		})
	}

	cols := 2
	if narrow {
		cols = 1
	}

	renderModelCard := func(mIdx int, expectedModelID string) {
		resolveModel := func() (*domain.CustomModelProvider, *domain.CustomModelEntry, int, bool) {
			pr, _, ok := curProv()
			if !ok {
				return nil, nil, -1, false
			}
			if mIdx >= 0 && mIdx < len(pr.Models) && pr.Models[mIdx].ID == expectedModelID {
				return pr, &pr.Models[mIdx], mIdx, true
			}
			for i := range pr.Models {
				if pr.Models[i].ID == expectedModelID {
					return pr, &pr.Models[i], i, true
				}
			}
			return nil, nil, -1, false
		}

		pr0, m0, _, ok0 := resolveModel()
		if !ok0 {
			return
		}
		api0 := domain.NormalizeProviderAPI(pr0.API)
		logoRT := firstLogoRuntimeForProvider(domain.NormalizeCustomProviderAgents(api0, pr0.Agents))

		isEditingFn := func() bool {
			_ = rx.mpRev.Get()
			_, _, ci, ok := resolveModel()
			return ok && s.mp.editingModelIdx == ci+1
		}

		s.mpModelCard(s.palPeek(), mpModelCardOpts{
			Key:         fmt.Sprintf("mp-model-%s-%s", provID, expectedModelID),
			LogoRuntime: logoRT,
			LogoModelID: provID + "/" + m0.ID,
			Name:        m0.Name,
			NameFn: func() string {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				if _, m, _, ok := resolveModel(); ok {
					return m.Name
				}
				return m0.Name
			},
			ModelID: m0.ID,
			Caps:    m0.ResolveCapabilities(api0),
			CapsFn: func() domain.ModelCapabilities {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				if pr, m, _, ok := resolveModel(); ok {
					return m.ResolveCapabilities(domain.NormalizeProviderAPI(pr.API))
				}
				return domain.ModelCapabilities{}
			},
			DisabledFn: func() bool {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				if _, m, _, ok := resolveModel(); ok {
					return !m.Enabled
				}
				return false
			},
			SelectedFn: isEditingFn,
			TopRight: func() {
				nebulaToggleSwitch(s.pal, fmt.Sprintf("mp-m-en-%s-%d", provID, mIdx), func() string {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					if _, m, _, ok := resolveModel(); ok {
						return m.Name
					}
					return m0.Name
				}, func() bool {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					if _, m, _, ok := resolveModel(); ok {
						return m.Enabled
					}
					return false
				}, false, func(next bool) {
					if _, m, _, ok := resolveModel(); ok {
						m.Enabled = next
						s.bumpMP()
						s.bumpSettings()
					}
				})
			},
			FooterLeft: func() {
				s.mpModelAgentScopePill(
					fmt.Sprintf("%s-%d", provID, mIdx),
					func() mpAgentScopeState {
						_ = rx.mpRev.Get()
						_ = rx.settingsRev.Get()
						pr, m, _, ok := resolveModel()
						if !ok {
							return mpAgentScopeState{}
						}
						api := domain.NormalizeProviderAPI(pr.API)
						parentAgents := domain.NormalizeCustomProviderAgents(api, pr.Agents)
						return mpAgentScopeState{
							api:          api,
							parentAgents: parentAgents,
							effAgents:    m.EffectiveAgents(*pr),
							hasOverride:  len(m.Agents) > 0,
						}
					},
					func(rtID string) {
						if pr, m, _, ok := resolveModel(); ok {
							api := domain.NormalizeProviderAPI(pr.API)
							m.Agents = toggleAgentInOverride(api, m.EffectiveAgents(*pr), rtID)
							s.bumpMP()
							s.bumpSettings()
						}
					},
					func() {
						if _, m, _, ok := resolveModel(); ok {
							m.Agents = nil
							s.bumpMP()
							s.bumpSettings()
						}
					},
				)
			},
			FooterRight: func() {
				editBtn := ui.ButtonBase().Key(fmt.Sprintf("mp-m-ed-%s-%d", provID, mIdx)).Label(s.trSig("Edit model parameters")).Style(
					style.Width(24), style.Height(24), style.Radius(6),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Cursor(style.CursorPointer), style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						if isEditingFn() {
							return style.Of(
								style.Background(p.AccentSurface),
								style.BorderColor(p.Accent.Alpha(0.38)),
								style.TextColor(p.Accent),
								p.TransitionAttr,
							)
						}
						return style.Of(
							style.BorderColor(style.Transparent),
							style.TextColor(p.IconMuted),
							style.Hover(
								style.Background(settingsGlassHoverBg(p)),
								style.BorderColor(settingsGlassHoverBorder(p)),
							),
							p.TransitionAttr,
						)
					}),
				)
				editBtn.Children(func() {
					ui.Icon(kubai.SlidersHorizontal()).Style(style.FontSize(12))
				}).OnClick(func() {
					_, m, ci, ok := resolveModel()
					if !ok {
						return
					}
					if s.mp.editingModelIdx == ci+1 {
						s.mp.editingModelIdx = 0
						s.mp.editingModelKey = ""
					} else {
						s.mp.editingModelIdx = ci + 1
						s.mp.editingModelKey = provID + "\x00" + m.ID
						if m.ContextWindow > 0 {
							s.mp.editModelCtx = strconv.FormatInt(m.ContextWindow, 10)
						} else {
							s.mp.editModelCtx = ""
						}
						if m.MaxTokens > 0 {
							s.mp.editModelMaxTok = strconv.FormatInt(m.MaxTokens, 10)
						} else {
							s.mp.editModelMaxTok = ""
						}
					}
					s.bumpMP()
				})
				overlay.Tooltip(editBtn, s.trSig("Edit model parameters"), overlay.TooltipProps{})

				rmBtn := ui.ButtonBase().Key(fmt.Sprintf("mp-m-rm-%s-%d", provID, mIdx)).Label(s.trSig("Remove model")).Style(
					style.Width(24), style.Height(24), style.Radius(6),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Cursor(style.CursorPointer), style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.BorderColor(style.Transparent),
							style.TextColor(p.IconMuted),
							style.Hover(
								style.Background(p.DangerSurface),
								style.BorderColor(p.Danger.Alpha(0.30)),
								style.TextColor(p.Danger),
							),
							p.TransitionAttr,
						)
					}),
				)
				rmBtn.Children(func() {
					ui.Icon(kubai.Trash2()).Style(style.FontSize(12))
				}).OnClick(func() {
					pr, _, ci, ok := resolveModel()
					if !ok {
						return
					}
					pr.Models = append(pr.Models[:ci], pr.Models[ci+1:]...)
					if s.mp.editingModelIdx == ci+1 {
						s.mp.editingModelIdx = 0
						s.mp.editingModelKey = ""
					} else if s.mp.editingModelIdx > ci+1 {
						s.mp.editingModelIdx--
					}
					s.bumpMP()
					s.bumpSettings()
				})
				overlay.Tooltip(rmBtn, s.trSig("Remove model"), overlay.TooltipProps{})
			},
		})
	}

	renderCardRow := func(r mpProvListRow) {
		editedInRowMemo := ui.NewMemo(func() int {
			_ = rx.mpRev.Get()
			_ = rx.settingsRev.Get()
			pr, _, ok := curProv()
			if !ok {
				return -1
			}
			for ci := 0; ci < r.count; ci++ {
				mi := r.mIdx0
				if ci == 1 {
					mi = r.mIdx1
				}
				if s.mp.editingModelIdx == mi+1 && mi >= 0 && mi < len(pr.Models) {
					return mi
				}
			}
			return -1
		})

		ui.Column().Key(fmt.Sprintf("mp-prov-row-%s-%d", provID, r.rowIdx)).Style(style.Width(style.Fill), style.Gap(10), style.Padding(0, 0, 10, 0)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
				renderModelCard(r.mIdx0, r.mID0)
				if r.count > 1 {
					renderModelCard(r.mIdx1, r.mID1)
				}
				for pad := r.count; pad < r.cols; pad++ {
					mpModelCardGridPlaceholder()
				}
			})
			ui.Dynamic(func() {
				edited := editedInRowMemo.Get()
				if edited >= 0 {
					if _, provIdx, ok := curProv(); ok {
						s.renderInlineModelParamEditor(s.palPeek(), provIdx, edited, narrow)
					}
				}
			})
		})
	}

	buildRows := func(includeHeader bool) []mpProvListRow {
		_, _, _, _, visible := computeStats()
		pr, _, ok := curProv()
		rowCount := (len(visible) + cols - 1) / cols
		capN := rowCount
		if includeHeader {
			capN++
		}
		out := make([]mpProvListRow, 0, capN)
		if includeHeader {
			out = append(out, mpProvListRow{key: "__prov_hdr__" + provID, isHeader: true})
		}
		if !ok {
			return out
		}
		for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
			start := rowIdx * cols
			end := min(start+cols, len(visible))
			m0 := visible[start]
			item := mpProvListRow{
				rowIdx: rowIdx,
				cols:   cols,
				count:  end - start,
				mIdx0:  m0,
				mID0:   pr.Models[m0].ID,
			}
			if end-start > 1 {
				m1 := visible[start+1]
				item.mIdx1 = m1
				item.mID1 = pr.Models[m1].ID
			}
			item.key = fmt.Sprintf("r:%d:%s|%d:%s", item.mIdx0, item.mID0, item.mIdx1, item.mID1)
			out = append(out, item)
		}
		return out
	}

	if narrow {
		renderModelsHeader()
		ui.For(func() []mpProvListRow { return buildRows(false) }, func(r mpProvListRow) string { return r.key }, renderCardRow)
		return
	}

	// Desktop: unified full-height virtualized list (Hero + Config + Cards) filling 100% of modal height.
	listEl := ui.List(
		func() []mpProvListRow { return buildRows(true) },
		func(r mpProvListRow) string { return r.key },
		func(r mpProvListRow, _ ui.ListRow) {
			if r.isHeader {
				renderModelsHeader()
				return
			}
			renderCardRow(r)
		},
	)
	listEl.TrackScroll(s.mp.providerModels.ensureScroll())
	s.mp.providerModels.boundsFn = listEl.Bounds
	s.mp.providerModels.scrollTo = listEl.ScrollTo
	listEl.Key("mp-provider-models-"+provID).
		Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0), style.Padding(0, 14, 14, 0)).
		ScrollbarInsets(style.Pad(4, 0, 10, 0))
}

func (s *desktop) renderInlineModelParamEditor(_ palette, provIdx, mIdx int, narrow bool) {
	rx := s.rxInit()
	if provIdx < 0 || provIdx >= len(s.settingsDraft.ModelProviders) {
		return
	}
	provInit := &s.settingsDraft.ModelProviders[provIdx]
	if mIdx < 0 || mIdx >= len(provInit.Models) {
		return
	}
	provID := provInit.ID
	modelID := provInit.Models[mIdx].ID
	keyBase := fmt.Sprintf("mp-medit-%s-%d", provID, mIdx)
	modelKey := provID + "\x00" + modelID
	if s.mp.editingModelKey != modelKey {
		s.mp.editingModelKey = modelKey
		mInit := &provInit.Models[mIdx]
		if mInit.ContextWindow > 0 {
			s.mp.editModelCtx = strconv.FormatInt(mInit.ContextWindow, 10)
		} else {
			s.mp.editModelCtx = ""
		}
		if mInit.MaxTokens > 0 {
			s.mp.editModelMaxTok = strconv.FormatInt(mInit.MaxTokens, 10)
		} else {
			s.mp.editModelMaxTok = ""
		}
	}

	curModel := func() (*domain.CustomModelEntry, bool) {
		pr, _, ok := s.resolveDraftProvider(provID, provIdx)
		if !ok {
			return nil, false
		}
		if mIdx >= 0 && mIdx < len(pr.Models) && pr.Models[mIdx].ID == modelID {
			return &pr.Models[mIdx], true
		}
		for i := range pr.Models {
			if pr.Models[i].ID == modelID {
				return &pr.Models[i], true
			}
		}
		return nil, false
	}

	ui.Column().Key(keyBase).Style(
		style.Width(style.Fill), style.Padding(13, 16), style.Gap(10), style.Radius(12),
		style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.BorderColor(p.Accent.Alpha(0.40)),
				style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 16, Spread: 0, Color: p.Accent.Alpha(0.10)}),
			)
		}),
	).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Icon(kubai.SlidersHorizontal()).Style(
				style.FontSize(13),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				style.NoShrink(true),
			)
			ui.Text(func() string {
				_ = rx.language.Get()
				return fmt.Sprintf("%s · %s", s.tr("Edit model capabilities"), modelID)
			}).Style(
				style.FontSize(12.5), style.FontWeight(620),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
			)
			ui.Dynamic(func() {
				_ = rx.language.Get()
				settingsGlassButton(s.pal(), keyBase+"-done", s.tr("Done"), kubai.Check(), true, false, false, func() {
					s.mp.editingModelIdx = 0
					s.mp.editingModelKey = ""
					s.bumpMP()
				})
			})
		})

		nameField := func() {
			ui.Column().Style(style.Grow(2), style.MinWidth(140), style.Gap(4)).Children(func() {
				ui.Text(s.trSig("Display name")).Style(
					style.FontSize(11), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				s.mpBoundTextField(keyBase+"-name", func() string {
					if m, ok := curModel(); ok {
						return m.Name
					}
					return ""
				}, func(v string) {
					if m, ok := curModel(); ok {
						m.Name = v
					}
				}, true, func() string { return modelID }, false, 32)
			})
		}
		ctxField := func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(110), style.Gap(4)).Children(func() {
				ui.Text(s.trSig("Context window")).Style(
					style.FontSize(11), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				s.mpBoundTextField(keyBase+"-ctx", func() string {
					return s.mp.editModelCtx
				}, func(v string) {
					s.mp.editModelCtx = v
					if m, ok := curModel(); ok {
						if raw := strings.TrimSpace(v); raw == "" {
							m.ContextWindow = 0
						} else if parsed, err := strconv.ParseInt(strings.ReplaceAll(raw, "_", ""), 10, 64); err == nil && parsed > 0 {
							m.ContextWindow = parsed
						}
					}
				}, true, func() string { return "128000" }, true, 32)
			})
		}
		maxField := func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(110), style.Gap(4)).Children(func() {
				ui.Text(s.trSig("Max output tokens")).Style(
					style.FontSize(11), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				s.mpBoundTextField(keyBase+"-max", func() string {
					return s.mp.editModelMaxTok
				}, func(v string) {
					s.mp.editModelMaxTok = v
					if m, ok := curModel(); ok {
						if raw := strings.TrimSpace(v); raw == "" {
							m.MaxTokens = 0
						} else if parsed, err := strconv.ParseInt(strings.ReplaceAll(raw, "_", ""), 10, 64); err == nil && parsed > 0 {
							m.MaxTokens = parsed
						}
					}
				}, true, func() string { return "16384" }, true, 32)
			})
		}
		if narrow {
			nameField()
			ui.Row().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
				ctxField()
				maxField()
			})
		} else {
			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Start)).Children(func() {
				nameField()
				ctxField()
				maxField()
			})
		}

		// Capability toggles: Vision + Tool Calling + Reasoning + Effort levels
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Wrap(true), style.Align(style.Center)).Children(func() {
			s.renderSmallIconTogglePill(s.palPeek(), keyBase+"-vis", s.trSig("Vision"), kubai.Eye(), func() bool {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				m, ok := curModel()
				return ok && m.InputImages
			}, func() {
				if m, ok := curModel(); ok {
					m.InputImages = !m.InputImages
					s.bumpMP()
					s.bumpSettings()
				}
			})
			s.renderSmallIconTogglePill(s.palPeek(), keyBase+"-tools", s.trSig("Tool calling"), kubai.Wrench(), func() bool {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				m, ok := curModel()
				return ok && m.SupportsToolCalling()
			}, func() {
				if m, ok := curModel(); ok {
					next := !m.SupportsToolCalling()
					m.ToolCalling = &next
					s.bumpMP()
					s.bumpSettings()
				}
			})
			s.renderSmallIconTogglePill(s.palPeek(), keyBase+"-rs", s.trSig("Reasoning"), kubai.Brain(), func() bool {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				m, ok := curModel()
				return ok && m.Reasoning
			}, func() {
				if m, ok := curModel(); ok {
					m.Reasoning = !m.Reasoning
					if !m.Reasoning {
						m.Efforts = nil
					}
					s.bumpMP()
					s.bumpSettings()
				}
			})
			ui.Box().Style(
				style.Width(1), style.Height(16),
				style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.NoShrink(true),
			)
			ui.Text(s.trSig("Efforts:")).Style(
				style.FontSize(11),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.SingleLine(true),
			)
			for _, lv := range []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax} {
				level := lv
				s.renderSmallTogglePill(s.palPeek(), keyBase+"-eff-"+string(level), func() string { return string(level) }, func() bool {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					m, ok := curModel()
					return ok && slices.Contains(m.EffectiveEfforts(), level)
				}, func() {
					if m, ok := curModel(); ok {
						cur := slices.Clone(m.EffectiveEfforts())
						if slices.Contains(cur, level) {
							cur = slices.DeleteFunc(cur, func(e domain.EffortLevel) bool { return e == level })
						} else {
							cur = append(cur, level)
						}
						m.Efforts = domain.NormalizeEffortLevels(cur)
						m.Reasoning = len(m.Efforts) > 0
						s.bumpMP()
						s.bumpSettings()
					}
				})
			}
		})
	})
}

type mpFetchedRow struct {
	id     string
	idx    int
	isLast bool
}

func (s *desktop) renderFetchedModelsDrawer(_ palette, idx int) {
	rx := s.rxInit()
	if idx < 0 || idx >= len(s.settingsDraft.ModelProviders) {
		return
	}
	provID := s.settingsDraft.ModelProviders[idx].ID
	curProv := func() (*domain.CustomModelProvider, int, bool) {
		return s.resolveDraftProvider(provID, idx)
	}

	fetchFilterSig := s.mpBoundStringSignal(
		func() string { return s.mp.fetchFilter },
		func(v string) { s.mp.fetchFilter = v },
	)

	computeVisible := func() []domain.CustomModelEntry {
		_ = rx.mpRev.Get()
		q := strings.ToLower(strings.TrimSpace(s.mp.fetchFilter))
		var visible []domain.CustomModelEntry
		for _, fm := range s.mp.fetched {
			if modelCatalogMatches(q, fm.ID, fm.Name, fm.OwnedBy) {
				visible = append(visible, fm)
			}
		}
		return visible
	}

	ui.Column().Key("mp-fetched-drawer").Style(
		style.Width(style.Fill), style.Padding(13, 15), style.Gap(10), style.Radius(radiusCard),
		style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.Background(p.AccentSurface.Alpha(0.32)),
				style.BorderColor(p.Accent.Alpha(0.35)),
			)
		}),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
			ui.Text(func() string {
				_ = rx.mpRev.Get()
				_ = rx.language.Get()
				return fmt.Sprintf(s.tr("Fetched %d models"), len(s.mp.fetched))
			}).Style(
				style.FontSize(12.5), style.FontWeight(620),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true),
			)
			ui.Box().Style(style.Grow(1), style.MinWidth(140)).Children(func() {
				s.glassSearchInput("mp-fetch-filter", fetchFilterSig, s.trSig("Filter fetched models…"), 28)
			})
			ui.Dynamic(func() {
				_ = rx.language.Get()
				visible := computeVisible()
				p := s.pal()
				settingsGlassButton(p, "mp-fetch-import-all", s.tr("Import all"), kubai.Plus(), false, false, len(visible) == 0, func() {
					pr, _, ok := curProv()
					if !ok {
						return
					}
					existing := make(map[string]bool, len(pr.Models))
					for _, m := range pr.Models {
						existing[strings.ToLower(m.ID)] = true
					}
					for _, fm := range computeVisible() {
						if existing[strings.ToLower(fm.ID)] {
							continue
						}
						entry := fm.Clone(pr.API)
						entry.Enabled = true
						pr.Models = append(pr.Models, entry)
						existing[strings.ToLower(fm.ID)] = true
					}
					s.bumpMP()
					s.bumpSettings()
				})
				settingsGlassButton(p, "mp-fetch-close", s.tr("Done"), kubai.Check(), true, false, false, func() {
					s.mp.fetched = nil
					s.mp.fetchFilter = ""
					s.mp.fetchedShowAll = false
					s.mp.fetchedList.reset()
					s.bumpMP()
				})
			})
		})

		ui.Show(func() bool {
			return len(computeVisible()) == 0
		}, func() {
			ui.Text(s.trSig("No matching models")).Style(
				style.FontSize(12),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.Padding(6, 4),
			)
		}, func() {
			const (
				rowH              float32 = 56
				defaultInlineRows int     = 8
			)
			ui.Column().Style(
				style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.Background(settingsGlassTint(p, 0.56, 0.42)),
						style.BorderColor(p.BorderSubtle),
					)
				}),
			).Children(func() {
				buildFetchedRows := func() []mpFetchedRow {
					_ = rx.mpRev.Get()
					vis := computeVisible()
					limit := len(vis)
					if !s.mp.fetchedShowAll && limit > defaultInlineRows {
						limit = defaultInlineRows
					}
					rows := make([]mpFetchedRow, limit)
					for i := 0; i < limit; i++ {
						fm := vis[i]
						rows[i] = mpFetchedRow{
							id:     fmt.Sprintf("%d:%s", i, fm.ID),
							idx:    i,
							isLast: i+1 == limit,
						}
					}
					return rows
				}
				// Render inline inside the parent provider detail scroll view to avoid nested scrollbars.
				ui.For(buildFetchedRows, func(r mpFetchedRow) string { return r.id }, func(r mpFetchedRow) {
					vis := ui.Untrack(computeVisible)
					if r.idx < 0 || r.idx >= len(vis) {
						return
					}
					fm := vis[r.idx]
					pr0, _, ok := curProv()
					if !ok {
						return
					}
					api := domain.NormalizeProviderAPI(pr0.API)
					logoRT := firstLogoRuntimeForProvider(domain.NormalizeCustomProviderAgents(api, pr0.Agents))
					caps := fm.ResolveCapabilities(api)

					isAdded := func() bool {
						_ = rx.mpRev.Get()
						_ = rx.settingsRev.Get()
						pr, _, ok := curProv()
						if !ok {
							return false
						}
						for _, m := range pr.Models {
							if strings.EqualFold(m.ID, fm.ID) {
								return true
							}
						}
						return false
					}
					lblFn := func() string {
						_ = rx.language.Get()
						if isAdded() {
							return "✓ " + s.tr("Added")
						}
						return "+ " + s.tr("Add")
					}

					rowAttrs := []style.Attr{
						style.Width(style.Fill), style.Height(rowH), style.Padding(0, 12), style.Gap(10), style.Align(style.Center),
					}
					if !r.isLast {
						rowAttrs = append(rowAttrs,
							style.BorderWidth(0, 0, 1, 0),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						)
					}
					ui.Row().Key("mp-fm-" + fm.ID).Style(rowAttrs...).Children(func() {
						modelLogo(logoRT, provID+"/"+fm.ID, 15)
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
							ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
								ui.Text(fm.Name).Style(
									style.FontSize(12.5), style.FontWeight(580),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
								)
								ui.Text(fm.ID).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(10.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.Ellipsis("…"),
								)
							})
							s.mpModelCapabilityBadges(s.palPeek(), caps)
						})
						btn := ui.ButtonBase().Key("mp-fm-add-"+fm.ID).Label(lblFn).Style(
							style.Height(24), style.Padding(0, 9), style.Radius(radiusControl),
							style.Align(style.Center), style.Cursor(style.CursorPointer), style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								if isAdded() {
									return style.Of(
										style.Background(p.SuccessSurface),
										style.BorderColor(p.Success.Alpha(0.32)),
										style.TextColor(p.Success),
										p.TransitionAttr,
									)
								}
								return style.Of(
									style.Background(settingsGlassControlBg(p, false)),
									style.BorderColor(p.Border),
									style.TextColor(p.Text),
									style.Hover(
										style.Background(p.AccentSurface),
										style.BorderColor(p.Accent.Alpha(0.42)),
									),
									p.TransitionAttr,
								)
							}),
						)
						btn.Children(func() {
							ui.Text(lblFn).Style(style.FontSize(11), style.FontWeight(560), style.SingleLine(true))
						}).OnClick(func() {
							pr, _, ok := curProv()
							if !ok {
								return
							}
							if ui.Untrack(isAdded) {
								pr.Models = slices.DeleteFunc(
									pr.Models,
									func(e domain.CustomModelEntry) bool { return strings.EqualFold(e.ID, fm.ID) },
								)
							} else {
								entry := fm.Clone(pr.API)
								entry.Enabled = true
								pr.Models = append(pr.Models, entry)
							}
							s.bumpMP()
							s.bumpSettings()
						})
					})
				})
				ui.Show(func() bool {
					return len(computeVisible()) > defaultInlineRows
				}, func() {
					ui.Row().Style(
						style.Width(style.Fill), style.Padding(8, 12), style.Justify(style.Center),
						style.BorderWidth(1, 0, 0, 0),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					).Children(func() {
						ui.Dynamic(func() {
							_ = rx.mpRev.Get()
							_ = rx.language.Get()
							total := len(computeVisible())
							lbl := fmt.Sprintf("%s (%d)", s.tr("Show all"), total)
							if s.mp.fetchedShowAll {
								lbl = s.tr("Show less")
							}
							settingsGlassButton(s.pal(), "mp-fetch-toggle-all", lbl, nil, false, false, false, func() {
								s.mp.fetchedShowAll = !s.mp.fetchedShowAll
								s.bumpMP()
							})
						})
					})
				})
			})
		})
	})
}
