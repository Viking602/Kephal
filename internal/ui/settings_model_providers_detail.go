package ui

import (
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"
)

// --- Modular Kephal Detail Editor for Custom Providers & Magpie Gateways ---

func (s *desktop) settingsProviderDetailEditor(c *ui.Context, p palette, idx int, narrow bool) {
	prov := &s.settingsDraft.ModelProviders[idx]
	provID := prov.ID
	api := domain.NormalizeProviderAPI(prov.API)
	prov.API = api
	prov.Agents = domain.NormalizeCustomProviderAgents(api, prov.Agents)
	isMagpie := api == domain.ProviderAPIMagpie
	provCount := len(s.settingsDraft.ModelProviders)

	// 1. Standalone Provider Hero Card (matches Agent Providers Hero Card silhouette)
	ui.Column(c.Key("mp-prov-hero-"+provID)).FillWidth().Radius(14).Clip().
		Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
		Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
		topRow := ui.Row(c).FillWidth().Padding(16, 18).Gap(14).AlignItems(ui.Center)
		if narrow {
			topRow.Column().AlignItems(ui.Stretch)
		}
		topRow.Children(func() {
			ui.Row(c).Grow(1).MinWidth(0).Gap(13).AlignItems(ui.Center).Children(func() {
				tone := ""
				if prov.Enabled && isMagpie {
					if st := s.magpieStatusForProvider(*prov); st != nil && st.Running && st.Error == "" {
						tone = "success"
					}
				}
				s.mpBrandTile(c, p, prov.ID, 42, tone)

				ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
					ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
						ui.Text(c, prov.Name).FontSize(16.5).FontWeight(660).TextColor(p.Text).SingleLine().Ellipsis("…")
						if prov.Enabled {
							s.mpStatusDotPill(c, p, "ok", s.tr("Enabled"))
						} else {
							s.mpStatusDotPill(c, p, "muted", s.tr("Disabled"))
						}
						if isMagpie {
							if status := s.magpieStatusForProvider(*prov); status != nil && status.Running && status.Version != "" {
								s.mpQuietBadge(c, p, "v"+status.Version, true, true)
							}
						}
						s.mpQuietBadge(c, p, prov.ID, false, true)
					})
					ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
						sub := strings.TrimSpace(prov.BaseURL)
						if sub == "" {
							sub = providerProtocolFullLabel(api)
						}
						ui.Text(c, sub).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextSubtle).
							SingleLine().Ellipsis("…").Selectable().MinWidth(0)
						if strings.TrimSpace(prov.BaseURL) != "" {
							action.CopyButton(c.Key("mp-copy-url-"+provID), prov.BaseURL, action.CopyButtonProps{Size: ltheme.Small})
						}
					})
				})
			})

			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Wrap().Children(func() {
				if isMagpie {
					settingsGlassButton(c, p, "mp-magpie-sync-"+provID, s.tr("Sync Magpie"), kubai.RefreshCw(), true, s.mp.magpieSyncing, strings.TrimSpace(prov.BaseURL) == "", func() {
						s.syncMagpieProviderModels(idx)
					})
				}
				settingsGlassButton(c, p, "mp-test-conn-"+provID, s.tr("Test connection"), kubai.Wifi(), true, s.mp.testing, strings.TrimSpace(prov.BaseURL) == "", func() {
					s.testProviderConnectionRPC(s.settingsDraft.ModelProviders[idx], false)
				})

				nebulaToggleSwitch(c, p, "mp-prov-enabled-"+provID, s.tr("Enable provider"), prov.Enabled, false, func(next bool) {
					s.settingsDraft.ModelProviders[idx].Enabled = next
				})

				ui.Box(c).Size(1, 18).Background(p.Border).Shrink(0)

				if provCount > 1 {
					if idx > 0 {
						s.mpHeroIconAction(c, p, "mp-up-"+provID, s.tr("Move earlier"), kubai.ArrowLeft(), false, func() {
							s.moveModelProvider(idx, -1)
						})
					}
					if idx < provCount-1 {
						s.mpHeroIconAction(c, p, "mp-dn-"+provID, s.tr("Move later"), kubai.ArrowRight(), false, func() {
							s.moveModelProvider(idx, 1)
						})
					}
				}
				s.mpHeroIconAction(c, p, "mp-prov-dup-"+provID, s.tr("Duplicate provider"), kubai.Copy(), false, func() {
					s.duplicateModelProviderAt(idx)
				})
				s.mpHeroIconAction(c, p, "mp-prov-del-"+provID, s.tr("Delete provider"), kubai.Trash2(), true, func() {
					s.removeModelProviderAt(idx)
				})
			})
		})

		if res := s.mp.testResult; res != nil {
			ui.Box(c).FillWidth().Padding(0, 18, 14, 18).Children(func() {
				s.renderTestConnectionBanner(c, p, res, func() {
					s.mp.testResult = nil
				})
			})
		}

		// Quiet Magpie live gateway hairline footer (zero loud rainbow badge soup)
		if isMagpie {
			s.renderMagpieGatewayStatusStrip(c, p, idx)
		}
	})

	// 2. Connection & Protocol Card (clean Kephal hairline settings rows)
	s.settingsFlatGroup(c, p, s.tr("Connection & protocol"), func() {
		// Row A: API Protocol
		protoRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
		if narrow {
			protoRow.Column().AlignItems(ui.Stretch)
		}
		protoRow.Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, s.tr("API protocol")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
				preview := computeProviderEndpointPreview(api, s.settingsDraft.ModelProviders[idx].BaseURL)
				if preview == "" {
					preview = providerProtocolFullLabel(api)
				}
				ui.Text(c, preview).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
			})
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
		})

		// Row B: Execution Agents
		s.renderProviderAgentsRow(c, p, "mp-prov-agent-"+provID, api, prov.Agents, narrow, func(nextAgents []string) {
			s.settingsDraft.ModelProviders[idx].Agents = domain.NormalizeCustomProviderAgents(api, nextAgents)
		})

		// Row C: Provider Name, Base URL & API Key (full-width frosted glass inputs)
		ui.Column(c).FillWidth().Padding(14, 18).Gap(12).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			nameCol := func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(5).Children(func() {
					ui.Text(c, s.tr("Provider name")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
					s.mpGlassTextField(c, p, "mp-name-"+provID, &s.settingsDraft.ModelProviders[idx].Name, "e.g. DeepSeek", false, 34)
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
				ui.Column(c).Grow(2).MinWidth(0).Gap(5).Children(func() {
					ui.Text(c, s.tr("Base URL")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
					s.mpGlassTextField(c, p, "mp-url-"+provID, &s.settingsDraft.ModelProviders[idx].BaseURL, urlPh, true, 34)
				})
			}
			if narrow {
				nameCol()
				urlCol()
			} else {
				ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Start).Children(func() {
					nameCol()
					urlCol()
				})
			}

			ui.Column(c).FillWidth().Gap(5).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
					ui.Text(c, s.tr("API Key")).FontSize(12).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					ui.Text(c, s.tr("Supports literal key, $ENV_VAR, or leave blank for local anonymous endpoints.")).
						FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				})
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					keyVal := strings.TrimSpace(s.settingsDraft.ModelProviders[idx].APIKey)
					if !s.mp.showAPIKey && keyVal != "" && !strings.HasPrefix(keyVal, "$") {
						masked := maskSecretKey(keyVal)
						maskBtn := ui.ButtonBase(c.Key("mp-key-mask-"+provID)).Label(s.tr("Click to edit API key")).
							Grow(1).MinWidth(0).Height(34).Padding(0, 11).Radius(9).
							AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
							Background(settingsGlassControlBg(p, false)).Border(1, p.Border).Transition(p.Transition)
						if maskBtn.Hovered() {
							maskBtn.Background(settingsGlassControlBg(p, true)).BorderColor(p.BorderStrong)
						}
						maskBtn.Children(func() {
							ui.Text(c, masked).Font(p.CodeFont).FontSize(12).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.mp.showAPIKey = true
						})
					} else {
						ui.Box(c).Grow(1).MinWidth(0).Children(func() {
							s.mpGlassTextField(c, p, "mp-key-"+provID, &s.settingsDraft.ModelProviders[idx].APIKey, s.apiKeyPlaceholder(api), true, 34)
						})
					}
					eyeLbl := s.tr("Show key")
					if s.mp.showAPIKey {
						eyeLbl = s.tr("Hide key")
					}
					settingsGlassButton(c, p, "mp-key-eye-"+provID, eyeLbl, kubai.Eye(), false, false, false, func() {
						s.mp.showAPIKey = !s.mp.showAPIKey
					})
				})
			})
		})

		// Row D: Collapsible Custom HTTP Headers (matches Agent Providers Custom Env Vars disclosure)
		s.renderCustomHeadersRow(c, p, "mp-hdr-"+provID, &s.settingsDraft.ModelProviders[idx].Headers, &s.mp.headersOpen, &s.mp.newHeaderKey, &s.mp.newHeaderVal)
	})

	// 3. Models Catalog Card
	s.settingsProviderModelsSection(c, p, idx, narrow)
}

func (s *desktop) mpHeroIconAction(c *ui.Context, p palette, key, label string, icon *ui.SVG, danger bool, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Size(28, 28).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if btn.Hovered() {
		if danger {
			btn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.32))
		} else {
			btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
		}
	} else {
		btn.Border(1, ui.Transparent)
	}
	btn.Children(func() {
		icCol := p.IconMuted
		if btn.Hovered() {
			if danger {
				icCol = p.Danger
			} else {
				icCol = p.Text
			}
		}
		ui.Icon(c, icon).FontSize(13.5).TextColor(icCol)
	}).OnClick(onClick)
	overlay.Tooltip(c, btn, label, overlay.TooltipProps{})
}

func (s *desktop) renderMagpieGatewayStatusStrip(c *ui.Context, p palette, idx int) {
	prov := s.settingsDraft.ModelProviders[idx]
	st := s.magpieStatusForProvider(prov)
	running := st != nil && st.Running && st.Error == ""

	ui.Column(c.Key("mp-magpie-hub-"+prov.ID)).FillWidth().Padding(11, 18).Gap(7).
		Background(settingsGlassTint(p, 0.28, 0.24)).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
			ui.Text(c, s.tr("Magpie Multi-Protocol Gateway")).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()
			switch {
			case running:
				lbl := s.tr("Running")
				if st.Version != "" {
					lbl = fmt.Sprintf("%s · v%s", s.tr("Running"), st.Version)
				}
				s.mpStatusDotPill(c, p, "ok", lbl)
			case s.mp.magpieSyncing || (st == nil && s.mp.magpieDetecting):
				s.mpStatusDotPill(c, p, "accent", s.tr("Probing"))
			default:
				s.mpStatusDotPill(c, p, "muted", s.tr("Not running"))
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
					ui.Text(c, strings.Join(meta, " · ")).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(11).TextColor(p.TextMuted).SingleLine()
				}
			}
		})

		// Calm per-agent wire routing summary (tiny logos + muted monospace routes, zero neon pill clutter)
		agents := domain.NormalizeCustomProviderAgents(domain.ProviderAPIMagpie, prov.Agents)
		if len(agents) > 0 {
			ui.Row(c).FillWidth().Gap(12).Wrap().AlignItems(ui.Center).Children(func() {
				for _, rtID := range agents {
					effAPI, effURL, ok := domain.ResolveProviderEndpointForRuntime(prov, rtID)
					if !ok {
						continue
					}
					routeDesc := fmt.Sprintf("%s → %s (%s)", runtimeShortName(rtID), providerProtocolCompactLabel(effAPI), compactURLPath(effURL))
					if rtID == "pi" || rtID == "dim" {
						routeDesc = fmt.Sprintf("%s → Responses / Anthropic", runtimeShortName(rtID))
					}
					ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
						runtimeLogo(c, rtID, 12)
						ui.Text(c, routeDesc).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					})
				}
			})
		}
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

func (s *desktop) renderCustomHeadersRow(c *ui.Context, p palette, keyPrefix string, headersPtr *map[string]string, openPtr *bool, newKeyPtr, newValPtr *string) {
	hdrCount := 0
	if headersPtr != nil && *headersPtr != nil {
		hdrCount = len(*headersPtr)
	}
	reduceMotion := s.reduceMotion(c)
	open := *openPtr

	root := ui.Column(c.Key(keyPrefix+"-wrap")).FillWidth().Padding(10, 18, 12, 18).Gap(0)
	prog := s.animatedDisclosureProgress(root, keyPrefix+"-fold", open, reduceMotion)
	root.Children(func() {
		lbl := s.tr("Custom HTTP headers")
		if hdrCount > 0 {
			lbl = fmt.Sprintf("%s (%d)", lbl, hdrCount)
		}
		hdr := ui.ButtonBase(c.Key(keyPrefix+"-toggle")).Label(lbl).
			Expanded(open).FillWidth().Height(30).Gap(7).Justify(ui.Start).AlignItems(ui.Center).
			Cursor(ui.CursorPointer)
		hdr.Children(func() {
			ui.Icon(c, kubai.ChevronRight()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0).Rotate(90 * prog)
			ui.Text(c, lbl).FontSize(13).FontWeight(560).TextColor(p.Text).Grow(1).MinWidth(0)
			if hdrCount > 0 {
				ui.Text(c, strconv.Itoa(hdrCount)).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11.5).TextColor(p.Accent).SingleLine()
			} else {
				ui.Text(c, s.tr("Optional")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
			}
		}).OnClick(func() {
			*openPtr = !open
		})

		s.animatedDisclosureBody(c, root, keyPrefix+"-body", open, prog, func() {
			ui.Column(c).FillWidth().Padding(10, 0, 2, 20).Gap(8).Children(func() {
				if headersPtr != nil && len(*headersPtr) > 0 {
					keys := make([]string, 0, len(*headersPtr))
					for k := range *headersPtr {
						keys = append(keys, k)
					}
					sort.Strings(keys)
					ui.Column(c).FillWidth().Radius(9).Clip().
						Background(settingsGlassTint(p, 0.36, 0.28)).Border(1, p.BorderSubtle).Children(func() {
						for i, hk := range keys {
							k := hk
							v := (*headersPtr)[k]
							row := ui.Row(c.Key(keyPrefix+"-row-"+k)).FillWidth().Padding(7, 10).Gap(8).AlignItems(ui.Center)
							if i+1 < len(keys) {
								row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
							}
							row.Children(func() {
								ui.Text(c, k).Font(p.CodeFont).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
								ui.Text(c, ":").Font(p.CodeFont).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
								ui.Text(c, v).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								rm := ui.ButtonBase(c.Key(keyPrefix+"-rm-"+k)).Label(s.tr("Remove")).
									Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
								if rm.Hovered() {
									rm.Background(p.DangerSurface)
								}
								rm.Children(func() {
									icCol := p.IconMuted
									if rm.Hovered() {
										icCol = p.Danger
									}
									ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(icCol)
								}).OnClick(func() {
									delete(*headersPtr, k)
									if len(*headersPtr) == 0 {
										*headersPtr = nil
									}
								})
							})
						}
					})
				}
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Box(c).Grow(1).MinWidth(120).Children(func() {
						s.mpGlassTextField(c, p, keyPrefix+"-nk", newKeyPtr, s.tr("Header name (e.g. X-Title)"), true, 32)
					})
					ui.Box(c).Grow(2).MinWidth(140).Children(func() {
						s.mpGlassTextField(c, p, keyPrefix+"-nv", newValPtr, s.tr("Header value"), true, 32)
					})
					canAdd := strings.TrimSpace(*newKeyPtr) != "" && strings.TrimSpace(*newValPtr) != ""
					settingsGlassButton(c, p, keyPrefix+"-add", s.tr("Add"), kubai.Plus(), false, false, !canAdd, func() {
						kk := strings.TrimSpace(*newKeyPtr)
						vv := strings.TrimSpace(*newValPtr)
						if kk == "" || vv == "" {
							return
						}
						if *headersPtr == nil {
							*headersPtr = map[string]string{}
						}
						(*headersPtr)[kk] = vv
						*newKeyPtr = ""
						*newValPtr = ""
					})
				})
			})
		})
	})
}

func (s *desktop) renderProtocolSegmentedControl(c *ui.Context, p palette, keyPrefix string, api domain.ProviderAPI, onChange func(domain.ProviderAPI)) {
	protoOrder := []domain.ProviderAPI{
		domain.ProviderAPIAnthropic,
		domain.ProviderAPIOpenAIResponses,
		domain.ProviderAPIOpenAICompletions,
		domain.ProviderAPIGoogle,
		domain.ProviderAPIMagpie,
	}
	protoLabels := []string{"Anthropic", "OpenAI Responses", "OpenAI Chat", "Gemini", s.tr("Magpie")}
	protoIdx := 2
	for i, pa := range protoOrder {
		if pa == api {
			protoIdx = i
			break
		}
	}
	ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).Wrap().AlignItems(ui.Center).
		Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
		for i, lbl := range protoLabels {
			mIdx := i
			active := protoIdx == mIdx
			btn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-%d", keyPrefix, mIdx))).Label(lbl).
				Height(28).Padding(0, 10).Radius(7).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			switch {
			case active:
				btn.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.35))
				if !p.Dark {
					btn.Shadow(0, 1, 4, 0, p.PrimaryFill.Alpha(0.08))
				}
			case btn.Hovered():
				btn.Background(settingsGlassHoverBg(p)).Border(1, ui.Transparent)
			default:
				btn.Background(ui.Transparent).Border(1, ui.Transparent)
			}
			btn.Children(func() {
				col := p.TextMuted
				if active {
					col = p.Text
				}
				ui.Text(c, lbl).FontSize(11.5).FontWeight(520).TextColor(col).SingleLine()
			}).OnClick(func() {
				if onChange != nil && mIdx >= 0 && mIdx < len(protoOrder) {
					onChange(protoOrder[mIdx])
				}
			})
		}
	})
}

func (s *desktop) renderProviderAgentsRow(c *ui.Context, p palette, keyPrefix string, api domain.ProviderAPI, selectedAgents []string, narrow bool, onUpdate func([]string)) {
	eligible := domain.CustomProviderRuntimes()
	supportingCount := len(domain.RuntimesSupportingProviderAPI(api))

	row := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
	if narrow {
		row.Column().AlignItems(ui.Stretch)
	}
	row.Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
			ui.Text(c, s.tr("Execution agents")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
			ui.Text(c, fmt.Sprintf(s.tr("%d compatible agents"), supportingCount)).FontSize(12).TextColor(p.TextMuted)
		})
		ui.Row(c).Gap(6).Wrap().AlignItems(ui.Center).Shrink(0).Children(func() {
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
	})
}

func (s *desktop) renderTestConnectionBanner(c *ui.Context, p palette, res *app.TestProviderConnectionResult, onDismiss func()) {
	if res == nil {
		return
	}
	bg, bd, fg := p.DangerSurface, p.Danger.Alpha(0.30), p.Danger
	msg := res.Error
	if res.OK {
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.32), p.Success
		msg = fmt.Sprintf(s.tr("Connection verified · %dms · %d models found"), res.LatencyMs, res.ModelCount)
		if res.Version != "" {
			msg = fmt.Sprintf("Magpie v%s · %s", res.Version, msg)
		}
		if res.GroupCount > 0 {
			msg += fmt.Sprintf(" (%s)", fmt.Sprintf(s.tr("%d groups"), res.GroupCount))
		}
	}
	ui.Row(c).FillWidth().Padding(9, 12).Gap(8).Radius(9).AlignItems(ui.Center).
		Background(bg).Border(1, bd).Children(func() {
		if res.OK {
			ui.Icon(c, kubai.Check()).FontSize(13).TextColor(fg).Shrink(0)
		}
		ui.Text(c, msg).FontSize(12).FontWeight(540).TextColor(fg).Grow(1).MinWidth(0)
		if onDismiss != nil {
			x := ui.ButtonBase(c.Key("mp-test-banner-x")).Label(s.tr("Close")).
				Size(20, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
			x.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(fg) }).OnClick(onDismiss)
		}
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
	groupCount := 0
	for _, m := range prov.Models {
		if m.Enabled {
			enabledModels++
		}
		if m.IsRoutingGroup() {
			groupCount++
		}
	}

	// Section header toolbar above card (matches Extensions section header + actions pattern)
	ui.Column(c.Key("mp-models-section-"+provID)).FillWidth().Gap(8).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Padding(0, 4).Children(func() {
			ui.Text(c, fmt.Sprintf("%s (%d/%d)", s.tr("Models"), enabledModels, len(prov.Models))).
				FontSize(12).FontWeight(620).TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			if len(prov.Models) >= 2 {
				allOn := enabledModels == len(prov.Models)
				bulkLbl := s.tr("Enable all")
				if allOn {
					bulkLbl = s.tr("Disable all")
				}
				settingsGlassButton(c, p, "mp-bulk-toggle-"+provID, bulkLbl, nil, false, false, false, func() {
					next := !allOn
					for mi := range s.settingsDraft.ModelProviders[idx].Models {
						s.settingsDraft.ModelProviders[idx].Models[mi].Enabled = next
					}
				})
			}
			manLbl := s.tr("Add manually")
			if s.mp.manualAddOpen {
				manLbl = s.tr("Hide manual form")
			}
			settingsGlassButton(c, p, "mp-toggle-manual-"+provID, manLbl, kubai.Plus(), false, false, false, func() {
				s.mp.manualAddOpen = !s.mp.manualAddOpen
			})
			settingsGlassButton(c, p, "mp-fetch-models-"+provID, s.tr("Fetch models"), kubai.Download(), true, s.mp.fetching, strings.TrimSpace(prov.BaseURL) == "", func() {
				s.fetchRemoteProviderModels(s.settingsDraft.ModelProviders[idx])
			})
		})

		// Main Frosted Glass Models Card
		ui.Column(c).FillWidth().Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {

			// Integrated Search + Scope Filter Toolbar inside top of card
			showSearch := len(prov.Models) >= 4 || strings.TrimSpace(s.mp.modelFilter) != ""
			showScope := len(prov.Models) >= 3
			if showSearch || showScope {
				ui.Row(c).FillWidth().Padding(12, 16).Gap(10).AlignItems(ui.Center).Wrap().
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					if showSearch {
						ui.Box(c).Grow(1).MinWidth(200).Children(func() {
							s.mpSearchBar(c, p, "mp-model-filter-"+provID, &s.mp.modelFilter, s.tr("Search models…"), 30)
						})
					} else {
						ui.Spacer(c)
					}
					if showScope {
						scopeLabels := []string{
							s.tr("All"),
							fmt.Sprintf(s.tr("%d enabled"), enabledModels),
						}
						scopeVals := []string{"", "enabled"}
						if groupCount > 0 {
							scopeLabels = append(scopeLabels, fmt.Sprintf("%s (%d)", s.tr("Groups"), groupCount))
							scopeVals = append(scopeVals, "groups")
						}
						activeIdx := 0
						for si, sv := range scopeVals {
							if s.mp.modelScope == sv {
								activeIdx = si
								break
							}
						}
						settingsGlassSegmented(c, p, "mp-scope-"+provID, scopeLabels, activeIdx, func(nextIdx int) {
							if nextIdx >= 0 && nextIdx < len(scopeVals) {
								s.mp.modelScope = scopeVals[nextIdx]
							}
						})
					}
				})
			}

			if s.mp.fetchErr != "" {
				ui.Box(c).FillWidth().Padding(12, 18).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Row(c).FillWidth().Padding(8, 11).Gap(8).Radius(9).AlignItems(ui.Center).
						Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.30)).Children(func() {
						ui.Text(c, s.mp.fetchErr).FontSize(12).TextColor(p.Danger).Grow(1).MinWidth(0)
						dismiss := ui.ButtonBase(c.Key("mp-fetch-err-x")).Label(s.tr("Close")).
							Size(20, 20).Radius(5).Center().Cursor(ui.CursorPointer)
						dismiss.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.Danger) }).
							OnClick(func() { s.mp.fetchErr = "" })
					})
				})
			}

			if len(s.mp.fetched) > 0 {
				s.renderFetchedModelsDrawer(c, p, idx)
			}

			// Manual Add Model Inline Panel
			if s.mp.manualAddOpen || len(prov.Models) == 0 {
				ui.Column(c.Key("mp-add-model-box-"+provID)).FillWidth().Padding(14, 18).Gap(10).
					Background(settingsGlassTint(p, 0.30, 0.24)).
					BorderWidth(0, 0, func() float32 {
						if len(prov.Models) > 0 {
							return 1
						}
						return 0
					}(), 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Icon(c, kubai.Plus()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
						ui.Text(c, s.tr("Add model manually")).FontSize(12.5).FontWeight(600).TextColor(p.Text)
					})
					idField := func() {
						ui.Box(c).Grow(2).MinWidth(150).Children(func() {
							s.mpGlassTextField(c, p, "mp-new-mid-"+provID, &s.mp.newModelID, s.tr("Model ID (e.g. deepseek-chat)"), true, 32)
						})
					}
					nameField := func() {
						ui.Box(c).Grow(2).MinWidth(130).Children(func() {
							s.mpGlassTextField(c, p, "mp-new-mname-"+provID, &s.mp.newModelName, s.tr("Display name (optional)"), false, 32)
						})
					}
					ctxField := func() {
						ui.Box(c).Width(130).Children(func() {
							s.mpGlassTextField(c, p, "mp-new-mctx-"+provID, &s.mp.newModelCtx, s.tr("Context (e.g. 128000)"), true, 32)
						})
					}
					maxField := func() {
						ui.Box(c).Width(138).Children(func() {
							s.mpGlassTextField(c, p, "mp-new-mmax-"+provID, &s.mp.newModelMaxTok, s.tr("Max output (e.g. 16384)"), true, 32)
						})
					}
					if narrow {
						idField()
						nameField()
						ui.Row(c).FillWidth().Gap(8).Children(func() {
							ctxField()
							maxField()
						})
					} else {
						ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
							idField()
							nameField()
							ctxField()
							maxField()
						})
					}

					ui.Row(c).FillWidth().Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
						s.renderSmallTogglePill(c, p, "mp-new-reason-"+provID, s.tr("Reasoning"), s.mp.newModelReason, func() {
							s.mp.newModelReason = !s.mp.newModelReason
						})
						s.renderSmallTogglePill(c, p, "mp-new-vision-"+provID, s.tr("Vision"), s.mp.newModelVision, func() {
							s.mp.newModelVision = !s.mp.newModelVision
						})
						ui.Box(c).Size(1, 16).Background(p.BorderSubtle).Shrink(0)
						ui.Text(c, s.tr("Agents:")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
						effNewAgents := s.mp.newModelAgents
						if len(effNewAgents) == 0 {
							effNewAgents = parentAgents
						}
						for _, desc := range eligible {
							rtID := desc.ID
							allowed := slices.Contains(parentAgents, rtID) && domain.ProviderAPISupportsRuntime(api, rtID)
							sel := allowed && slices.Contains(effNewAgents, rtID)
							s.renderAgentSelectChip(c, p, "mp-new-agent-"+provID+"-"+rtID, rtID, desc.Capabilities.CustomProviders, sel, !allowed, func() {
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
				nebulaEmptyState(c, p, kubai.Layers(), s.tr("No models available"), "", "", nil)
				return
			}

			mq := strings.ToLower(strings.TrimSpace(s.mp.modelFilter))
			var visible []int
			for i, m := range prov.Models {
				if (s.mp.modelScope == "enabled" && !m.Enabled) || (s.mp.modelScope == "groups" && !m.IsRoutingGroup()) {
					continue
				}
				if modelCatalogMatches(mq, m.ID, m.Name, m.OwnedBy) {
					visible = append(visible, i)
				}
			}

			renderModel := func(mIdx int, dividerBelow bool) {
				m := prov.Models[mIdx]
				effAgents := m.EffectiveAgents(*prov)
				isEditing := s.mp.editingModelIdx == mIdx+1

				wrap := ui.Column(c.Key(fmt.Sprintf("mp-model-wrap-%s-%d", provID, mIdx))).FillWidth()
				if dividerBelow {
					wrap.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
				}
				wrap.Children(func() {
					row := ui.Row(c.Key(fmt.Sprintf("mp-model-%s-%d", provID, mIdx))).FillWidth().
						MinHeight(58).Padding(10, 18).Gap(12).AlignItems(ui.Center)
					if isEditing {
						row.Background(p.AccentSurface.Alpha(0.28))
					}
					row.Children(func() {
						nebulaToggleSwitch(c, p, fmt.Sprintf("mp-m-en-%s-%d", provID, mIdx), m.Name, m.Enabled, false, func(next bool) {
							s.settingsDraft.ModelProviders[idx].Models[mIdx].Enabled = next
						})
						s.mpModelIconTile(c, p, logoRT, provID+"/"+m.ID)
						ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
								nameCol := p.Text
								if !m.Enabled {
									nameCol = p.TextSubtle
								}
								ui.Text(c, m.Name).FontSize(13).FontWeight(580).TextColor(nameCol).SingleLine().Ellipsis("…").MinWidth(0)
								if m.IsRoutingGroup() {
									s.mpQuietBadge(c, p, s.tr("Group"), true, false)
								}
								if api == domain.ProviderAPIMagpie && m.PrefersAnthropicNative() {
									s.mpQuietBadge(c, p, "Anthropic", false, false)
								}
								if m.ContextWindow > 0 {
									s.mpQuietBadge(c, p, formatModelContextBadge(logoRT, domain.ModelInfo{
										ID:            m.ID,
										ContextWindow: &domain.ContextWindowInfo{Default: m.ContextWindow},
									}), false, true)
								}
								if m.Reasoning {
									lbl := s.tr("Reasoning")
									if len(m.Efforts) > 0 {
										lbl = fmt.Sprintf("%s · %d", lbl, len(m.Efforts))
									}
									s.mpQuietBadge(c, p, lbl, false, false)
								}
								if m.InputImages {
									s.mpQuietBadge(c, p, s.tr("Vision"), false, false)
								}
							})
							ui.Text(c, provID+"/"+m.ID).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})

						// Compact trailing controls: Agent Scope popover pill + Edit params + Remove
						ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							s.mpModelAgentScopePill(
								c, p,
								fmt.Sprintf("%s-%d", provID, mIdx),
								api,
								parentAgents,
								effAgents,
								len(m.Agents) > 0,
								func(rtID string) {
									s.settingsDraft.ModelProviders[idx].Models[mIdx].Agents = toggleAgentInOverride(api, effAgents, rtID)
								},
								func() {
									s.settingsDraft.ModelProviders[idx].Models[mIdx].Agents = nil
								},
							)

							editBtn := ui.ButtonBase(c.Key(fmt.Sprintf("mp-m-ed-%s-%d", provID, mIdx))).Label(s.tr("Edit model parameters")).
								Size(26, 26).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
							if isEditing {
								editBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.36))
							} else if editBtn.Hovered() {
								editBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
							} else {
								editBtn.Border(1, ui.Transparent)
							}
							editBtn.Children(func() {
								icCol := p.IconMuted
								if isEditing {
									icCol = p.Accent
								}
								ui.Icon(c, kubai.SlidersHorizontal()).FontSize(12.5).TextColor(icCol)
							}).OnClick(func() {
								if isEditing {
									s.mp.editingModelIdx = 0
								} else {
									s.mp.editingModelIdx = mIdx + 1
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
							})
							overlay.Tooltip(c, editBtn, s.tr("Edit model parameters"), overlay.TooltipProps{})

							rmBtn := ui.ButtonBase(c.Key(fmt.Sprintf("mp-m-rm-%s-%d", provID, mIdx))).Label(s.tr("Remove model")).
								Size(26, 26).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
							if rmBtn.Hovered() {
								rmBtn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.30))
							} else {
								rmBtn.Border(1, ui.Transparent)
							}
							rmBtn.Children(func() {
								icCol := p.IconMuted
								if rmBtn.Hovered() {
									icCol = p.Danger
								}
								ui.Icon(c, kubai.Trash2()).FontSize(12.5).TextColor(icCol)
							}).OnClick(func() {
								list := s.settingsDraft.ModelProviders[idx].Models
								s.settingsDraft.ModelProviders[idx].Models = append(list[:mIdx], list[mIdx+1:]...)
								if s.mp.editingModelIdx == mIdx+1 {
									s.mp.editingModelIdx = 0
								} else if s.mp.editingModelIdx > mIdx+1 {
									s.mp.editingModelIdx--
								}
							})
						})
					})

					if isEditing {
						s.renderInlineModelParamEditor(c, p, idx, mIdx, narrow)
					}
				})
			}

			switch {
			case len(visible) == 0:
				nebulaEmptyState(c, p, kubai.Search(), s.tr("No matching models"), "", "", nil)
			case len(visible) <= 12:
				ui.Column(c).FillWidth().Children(func() {
					for vi, mIdx := range visible {
						renderModel(mIdx, vi+1 < len(visible))
					}
				})
			default:
				s.mp.providerModels.Key = func(i int) any { return prov.Models[visible[i]].ID }
				ui.List(c.Key("mp-provider-models-"+provID), &s.mp.providerModels, len(visible), func(i int) {
					renderModel(visible[i], i+1 < len(visible))
				}).FillWidth().Height(440)
			}
		})
	})
}

func (s *desktop) renderInlineModelParamEditor(c *ui.Context, p palette, provIdx, mIdx int, narrow bool) {
	prov := &s.settingsDraft.ModelProviders[provIdx]
	m := &prov.Models[mIdx]
	keyBase := fmt.Sprintf("mp-medit-%s-%d", prov.ID, mIdx)

	padLeft := float32(60)
	if narrow {
		padLeft = 18
	}
	ui.Column(c.Key(keyBase)).FillWidth().Padding(12, 18, 14, padLeft).Gap(10).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Background(settingsGlassTint(p, 0.30, 0.24)).Children(func() {
		nameField := func() {
			ui.Column(c).Grow(2).MinWidth(140).Gap(4).Children(func() {
				ui.Text(c, s.tr("Display name")).FontSize(11).FontWeight(560).TextColor(p.TextSubtle)
				s.mpGlassTextField(c, p, keyBase+"-name", &m.Name, m.ID, false, 32)
			})
		}
		ctxField := func() {
			ui.Column(c).Grow(1).MinWidth(110).Gap(4).Children(func() {
				ui.Text(c, s.tr("Context window")).FontSize(11).FontWeight(560).TextColor(p.TextSubtle)
				s.mpGlassTextField(c, p, keyBase+"-ctx", &s.mp.editModelCtx, "128000", true, 32)
				if raw := strings.TrimSpace(s.mp.editModelCtx); raw == "" {
					m.ContextWindow = 0
				} else if parsed, err := strconv.ParseInt(strings.ReplaceAll(raw, "_", ""), 10, 64); err == nil && parsed > 0 {
					m.ContextWindow = parsed
				}
			})
		}
		maxField := func() {
			ui.Column(c).Grow(1).MinWidth(110).Gap(4).Children(func() {
				ui.Text(c, s.tr("Max output tokens")).FontSize(11).FontWeight(560).TextColor(p.TextSubtle)
				s.mpGlassTextField(c, p, keyBase+"-max", &s.mp.editModelMaxTok, "16384", true, 32)
				if raw := strings.TrimSpace(s.mp.editModelMaxTok); raw == "" {
					m.MaxTokens = 0
				} else if parsed, err := strconv.ParseInt(strings.ReplaceAll(raw, "_", ""), 10, 64); err == nil && parsed > 0 {
					m.MaxTokens = parsed
				}
			})
		}
		if narrow {
			nameField()
			ui.Row(c).FillWidth().Gap(10).Children(func() {
				ctxField()
				maxField()
			})
		} else {
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Start).Children(func() {
				nameField()
				ctxField()
				maxField()
			})
		}

		// Vision + Reasoning + Effort levels
		ui.Row(c).FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
			s.renderSmallTogglePill(c, p, keyBase+"-vis", s.tr("Vision"), m.InputImages, func() {
				m.InputImages = !m.InputImages
			})
			s.renderSmallTogglePill(c, p, keyBase+"-rs", s.tr("Reasoning"), m.Reasoning, func() {
				m.Reasoning = !m.Reasoning
				if !m.Reasoning {
					m.Efforts = nil
				}
			})
			ui.Box(c).Size(1, 16).Background(p.BorderSubtle).Shrink(0)
			ui.Text(c, s.tr("Efforts:")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
			effList := m.EffectiveEfforts()
			for _, lv := range []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax} {
				level := lv
				active := slices.Contains(effList, level)
				s.renderSmallTogglePill(c, p, keyBase+"-eff-"+string(level), string(level), active, func() {
					cur := slices.Clone(m.EffectiveEfforts())
					if slices.Contains(cur, level) {
						cur = slices.DeleteFunc(cur, func(e domain.EffortLevel) bool { return e == level })
					} else {
						cur = append(cur, level)
					}
					m.Efforts = domain.NormalizeEffortLevels(cur)
					m.Reasoning = len(m.Efforts) > 0
				})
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
		if modelCatalogMatches(q, fm.ID, fm.Name, fm.OwnedBy) {
			visible = append(visible, fm)
		}
	}

	ui.Column(c.Key("mp-fetched-drawer")).FillWidth().Padding(14, 18).Gap(10).
		Background(p.AccentSurface.Alpha(0.28)).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
			ui.Text(c, fmt.Sprintf(s.tr("Fetched %d models"), len(s.mp.fetched))).
				FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()
			ui.Box(c).Grow(1).MinWidth(140).Children(func() {
				s.mpSearchBar(c, p, "mp-fetch-filter", &s.mp.fetchFilter, s.tr("Filter fetched models…"), 28)
			})
			settingsGlassButton(c, p, "mp-fetch-import-all", s.tr("Import all"), kubai.Plus(), false, false, len(visible) == 0, func() {
				for _, fm := range visible {
					if existing[strings.ToLower(fm.ID)] {
						continue
					}
					entry := fm.Clone(s.settingsDraft.ModelProviders[idx].API)
					entry.Enabled = true
					s.settingsDraft.ModelProviders[idx].Models = append(s.settingsDraft.ModelProviders[idx].Models, entry)
					existing[strings.ToLower(fm.ID)] = true
				}
			})
			settingsGlassButton(c, p, "mp-fetch-close", s.tr("Done"), kubai.Check(), true, false, false, func() {
				s.mp.fetched = nil
				s.mp.fetchFilter = ""
			})
		})

		if len(visible) == 0 {
			ui.Text(c, s.tr("No matching models")).FontSize(12).TextColor(p.TextSubtle).Padding(6, 4)
			return
		}

		ui.Column(c).FillWidth().Radius(10).Clip().
			Background(settingsGlassTint(p, 0.56, 0.42)).Border(1, p.BorderSubtle).Children(func() {
			const rowH float32 = 48
			s.mp.fetchedList.Key = func(i int) any { return visible[i].ID }
			ui.List(c.Key("mp-fetched-scroll"), &s.mp.fetchedList, len(visible), func(i int) {
				fm := visible[i]
				added := existing[strings.ToLower(fm.ID)]
				row := ui.Row(c.Key("mp-fm-"+fm.ID)).FillWidth().Height(rowH).Padding(0, 12).Gap(10).AlignItems(ui.Center)
				if i+1 < len(visible) {
					row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
				}
				row.Children(func() {
					modelLogo(c, logoRT, prov.ID+"/"+fm.ID, 15)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							ui.Text(c, fm.Name).FontSize(12.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
							if fm.IsRoutingGroup() {
								s.mpQuietBadge(c, p, s.tr("Group"), true, false)
							}
							if fm.ContextWindow > 0 {
								s.mpQuietBadge(c, p, formatModelContextBadge(logoRT, domain.ModelInfo{
									ID:            fm.ID,
									ContextWindow: &domain.ContextWindowInfo{Default: fm.ContextWindow},
								}), false, true)
							}
						})
						ui.Text(c, fm.ID).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					})
					if fm.Reasoning {
						s.mpQuietBadge(c, p, s.tr("Reasoning"), false, false)
					}
					lbl := "+ " + s.tr("Add")
					if added {
						lbl = "✓ " + s.tr("Added")
					}
					btn := ui.ButtonBase(c.Key("mp-fm-add-"+fm.ID)).Label(lbl).
						Height(24).Padding(0, 9).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
					if added {
						btn.Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.32))
					} else if btn.Hovered() {
						btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.42))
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
			}).FillWidth().Height(min(240, float32(len(visible))*rowH))
		})
	})
}
