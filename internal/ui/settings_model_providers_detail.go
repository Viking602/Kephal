package ui

import (
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"
)

// --- Right Detail Editor for Custom Providers & Magpie Gateways ---

func (s *desktop) settingsProviderDetailEditor(c *ui.Context, p palette, idx int, narrow bool) {
	prov := &s.settingsDraft.ModelProviders[idx]
	provID := prov.ID
	api := domain.NormalizeProviderAPI(prov.API)
	prov.API = api
	prov.Agents = domain.NormalizeCustomProviderAgents(api, prov.Agents)
	isMagpie := api == domain.ProviderAPIMagpie

	s.settingsFlatGroup(c, p, "", func() {
		// 1. Hero Header
		ui.Row(c).FillWidth().Padding(14, 16).Gap(11).AlignItems(ui.Center).Wrap().
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Box(c).Size(40, 40).Radius(10).Center().Shrink(0).
				Background(settingsGlassTint(p, 0.56, 0.44)).Border(1, p.Border).Children(func() {
				runtimeLogoTinted(c, prov.ID, 22, p.Text)
			})
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, prov.Name).FontSize(15).FontWeight(650).TextColor(p.Text).SingleLine().Ellipsis("…")
					if prov.Enabled {
						s.renderConnectedStatusPill(c, p, true, s.tr("Enabled"))
					} else {
						s.renderConnectedStatusPill(c, p, false, s.tr("Disabled"))
					}
					if isMagpie {
						if status := s.magpieStatusForProvider(*prov); status != nil && status.Running && status.Version != "" {
							ui.Text(c, "v"+status.Version).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(p.Accent).
								Padding(1, 6).Radius(999).Background(p.AccentSurface).SingleLine().Shrink(0)
						}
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
			dupBtn := ui.ButtonBase(c.Key("mp-prov-dup-"+provID)).Label(s.tr("Duplicate provider")).
				Size(28, 28).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
			if dupBtn.Hovered() {
				dupBtn.Background(settingsGlassHoverBg(p)).Border(1, p.Border)
			} else {
				dupBtn.Border(1, ui.Transparent)
			}
			dupBtn.Children(func() {
				ui.Icon(c, kubai.Copy()).FontSize(13).TextColor(p.TextMuted)
			}).OnClick(func() {
				s.duplicateModelProviderAt(idx)
			})
			overlay.Tooltip(c, dupBtn, s.tr("Duplicate provider"), overlay.TooltipProps{})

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

		// Dedicated Magpie Gateway Hub Banner
		if isMagpie {
			s.renderMagpieGatewayHubCard(c, p, idx)
		}

		// 2. Protocol & Execution Agents Compatibility Matrix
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

		// 3. Connection Details, Endpoint Preview & Custom HTTP Headers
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
			switch api {
			case domain.ProviderAPIMagpie:
				urlPh = "http://127.0.0.1:3425"
			case domain.ProviderAPIAnthropic:
				urlPh = "https://api.anthropic.com"
			case domain.ProviderAPIGoogle:
				urlPh = "https://generativelanguage.googleapis.com/v1beta"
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

			if preview := computeProviderEndpointPreview(api, s.settingsDraft.ModelProviders[idx].BaseURL); preview != "" {
				ui.Row(c).FillWidth().Padding(5, 9).Gap(6).Radius(7).AlignItems(ui.Center).
					Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
					ui.Icon(c, kubai.Globe()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, preview).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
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
				if isMagpie {
					ui.Text(c, s.tr("Kephal automatically adapts endpoints (/v1, root, /v1beta) and sends magpie-<agent> per-agent attribution on loopback.")).
						FontSize(11).TextColor(p.TextSubtle)
				}
			})

			// Collapsible Custom HTTP Headers editor
			s.renderCustomHeadersEditor(c, p, "mp-hdr-"+provID, &s.settingsDraft.ModelProviders[idx].Headers, &s.mp.headersOpen, &s.mp.newHeaderKey, &s.mp.newHeaderVal)
		})

		// 4. Models Catalog Manager
		s.settingsProviderModelsSection(c, p, idx, narrow)
	})
}

func (s *desktop) renderMagpieGatewayHubCard(c *ui.Context, p palette, idx int) {
	prov := s.settingsDraft.ModelProviders[idx]
	st := s.magpieStatusForProvider(prov)
	running := st != nil && st.Running && st.Error == ""

	ui.Box(c).FillWidth().Padding(12, 16, 0, 16).Children(func() {
		bg := settingsGlassTint(p, 0.48, 0.38)
		bd := p.Accent.Alpha(0.28)
		if running {
			bg = p.SuccessSurface.Alpha(0.32)
			bd = p.Success.Alpha(0.30)
		}
		ui.Column(c.Key("mp-magpie-hub-"+prov.ID)).FillWidth().Padding(11, 13).Gap(9).Radius(10).
			Background(bg).Border(1, bd).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
				runtimeLogoTinted(c, "magpie", 16, p.Text)
				ui.Text(c, s.tr("Magpie Multi-Protocol Gateway")).FontSize(12.5).FontWeight(630).TextColor(p.Text).SingleLine()
				switch {
				case running:
					lbl := s.tr("Running")
					if st.Version != "" {
						lbl = fmt.Sprintf("%s · v%s", s.tr("Running"), st.Version)
					}
					s.renderConnectedStatusPill(c, p, true, lbl)
				case s.mp.magpieSyncing || (st == nil && s.mp.magpieDetecting):
					s.renderConnectedStatusPill(c, p, false, s.tr("Probing"))
				default:
					s.renderConnectedStatusPill(c, p, false, s.tr("Not running"))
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
						ui.Text(c, strings.Join(meta, " · ")).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
					}
				}
			})

			// Per-agent automatic wire routing summary
			ui.Row(c).FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
				for _, rtID := range domain.NormalizeCustomProviderAgents(domain.ProviderAPIMagpie, prov.Agents) {
					effAPI, effURL, ok := domain.ResolveProviderEndpointForRuntime(prov, rtID)
					if !ok {
						continue
					}
					spec := agentColors(rtID, p.Dark)
					routeDesc := fmt.Sprintf("%s → %s (%s)", runtimeName(rtID), providerProtocolCompactLabel(effAPI), compactURLPath(effURL))
					if rtID == "pi" || rtID == "dim" {
						routeDesc = fmt.Sprintf("%s → Responses / Anthropic", runtimeName(rtID))
					}
					ui.Row(c).Height(22).Padding(0, 8, 0, 5).Gap(5).Radius(999).AlignItems(ui.Center).
						Background(spec.Acc2.Alpha(0.11)).Border(1, spec.Acc2.Alpha(0.30)).Children(func() {
						agentTileBadge(c, rtID, p.Dark, 13, false)
						ui.Text(c, routeDesc).FontSize(10.5).FontWeight(550).TextColor(p.Text).SingleLine()
					})
				}
			})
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

func (s *desktop) renderCustomHeadersEditor(c *ui.Context, p palette, keyPrefix string, headersPtr *map[string]string, openPtr *bool, newKeyPtr, newValPtr *string) {
	hdrCount := 0
	if headersPtr != nil && *headersPtr != nil {
		hdrCount = len(*headersPtr)
	}
	ui.Column(c.Key(keyPrefix + "-wrap")).FillWidth().Gap(7).Children(func() {
		toggle := ui.ButtonBase(c.Key(keyPrefix+"-toggle")).Label(s.tr("Custom HTTP headers")).
			Height(24).Padding(0, 6).Gap(5).Radius(6).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
		if toggle.Hovered() {
			toggle.Background(settingsGlassHoverBg(p))
		}
		toggle.Children(func() {
			ic := kubai.ChevronRight()
			if *openPtr {
				ic = kubai.ChevronDown()
			}
			ui.Icon(c, ic).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			lbl := s.tr("Custom HTTP headers")
			if hdrCount > 0 {
				lbl = fmt.Sprintf("%s (%d)", lbl, hdrCount)
			}
			ui.Text(c, lbl).FontSize(11.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
		}).OnClick(func() {
			*openPtr = !*openPtr
		})

		if !*openPtr {
			return
		}

		ui.Column(c.Key(keyPrefix+"-body")).FillWidth().Padding(9, 11).Gap(7).Radius(9).
			Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
			if headersPtr != nil && len(*headersPtr) > 0 {
				keys := make([]string, 0, len(*headersPtr))
				for k := range *headersPtr {
					keys = append(keys, k)
				}
				sort.Strings(keys)
				for _, hk := range keys {
					k := hk
					v := (*headersPtr)[k]
					ui.Row(c.Key(keyPrefix+"-row-"+k)).FillWidth().Padding(5, 8).Gap(8).Radius(7).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.55, 0.45)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, k).Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
						ui.Text(c, ":").Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
						ui.Text(c, v).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						rm := ui.ButtonBase(c.Key(keyPrefix+"-rm-"+k)).Label(s.tr("Remove")).
							Size(20, 20).Radius(5).Center().Cursor(ui.CursorPointer)
						if rm.Hovered() {
							rm.Background(p.DangerSurface)
						}
						rm.Children(func() {
							ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted)
						}).OnClick(func() {
							delete(*headersPtr, k)
							if len(*headersPtr) == 0 {
								*headersPtr = nil
							}
						})
					})
				}
			}
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				field.Input(c.Key(keyPrefix+"-nk"), newKeyPtr, field.InputProps{
					Placeholder: s.tr("Header name (e.g. X-Title)"),
					Size:        ltheme.Small,
				}).Grow(1).MinWidth(100)
				field.Input(c.Key(keyPrefix+"-nv"), newValPtr, field.InputProps{
					Placeholder: s.tr("Header value"),
					Size:        ltheme.Small,
				}).Grow(2).MinWidth(120)
				canAdd := strings.TrimSpace(*newKeyPtr) != "" && strings.TrimSpace(*newValPtr) != ""
				settingsGlassButton(c, p, keyPrefix+"-add", s.tr("Add"), kubai.Plus(), true, false, !canAdd, func() {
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
	ui.Column(c).FillWidth().Gap(5).Children(func() {
		ui.Text(c, s.tr("API protocol")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
		ui.Row(c).FillWidth().Padding(3).Gap(3).Radius(11).Wrap().
			Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
			for i, lbl := range protoLabels {
				mIdx := i
				active := protoIdx == mIdx
				btn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-%d", keyPrefix, mIdx))).Label(lbl).
					Height(25).Padding(0, 10).Radius(8).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				if active {
					btn.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.35))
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
						col, fw = p.Accent, 630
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

		// Capability-driven delivery notices for active agents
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
				}{fmt.Sprintf(s.tr("%s uses Kephal's local Responses↔Chat bridge automatically"), rtTitle), true})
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
		if res.Version != "" {
			msg = fmt.Sprintf("Magpie v%s · %s", res.Version, msg)
		}
		if res.GroupCount > 0 {
			msg += fmt.Sprintf(" (%s)", fmt.Sprintf(s.tr("%d groups"), res.GroupCount))
		}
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
	groupCount := 0
	for _, m := range prov.Models {
		if m.Enabled {
			enabledModels++
		}
		if m.IsRoutingGroup() {
			groupCount++
		}
	}

	ui.Column(c).FillWidth().Padding(13, 16).Gap(11).Children(func() {
		// Section Header + Scope Filter + Search + Bulk + Add/Fetch
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Wrap().Children(func() {
			ui.Text(c, fmt.Sprintf("%s (%d/%d)", s.tr("Models"), enabledModels, len(prov.Models))).
				FontSize(13.5).FontWeight(620).TextColor(p.Text)
			if len(prov.Models) >= 3 {
				s.renderSmallTogglePill(c, p, "mp-scope-all-"+provID, s.tr("All"), s.mp.modelScope == "", func() {
					s.mp.modelScope = ""
				})
				s.renderSmallTogglePill(c, p, "mp-scope-en-"+provID, fmt.Sprintf(s.tr("%d enabled"), enabledModels), s.mp.modelScope == "enabled", func() {
					if s.mp.modelScope == "enabled" {
						s.mp.modelScope = ""
					} else {
						s.mp.modelScope = "enabled"
					}
				})
				if groupCount > 0 {
					s.renderSmallTogglePill(c, p, "mp-scope-grp-"+provID, fmt.Sprintf("%s (%d)", s.tr("Groups"), groupCount), s.mp.modelScope == "groups", func() {
						if s.mp.modelScope == "groups" {
							s.mp.modelScope = ""
						} else {
							s.mp.modelScope = "groups"
						}
					})
				}
			}
			ui.Spacer(c)
			if len(prov.Models) >= 2 {
				allOn := enabledModels == len(prov.Models)
				bulkLbl := s.tr("Enable all")
				if allOn {
					bulkLbl = s.tr("Disable all")
				}
				settingsGlassButton(c, p, "mp-bulk-toggle-"+provID, bulkLbl, nil, true, false, false, func() {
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
			settingsGlassButton(c, p, "mp-toggle-manual-"+provID, manLbl, kubai.Plus(), true, false, false, func() {
				s.mp.manualAddOpen = !s.mp.manualAddOpen
			})
			settingsGlassButton(c, p, "mp-fetch-models-"+provID, s.tr("Fetch models"), kubai.Download(), true, s.mp.fetching, strings.TrimSpace(prov.BaseURL) == "", func() {
				s.fetchRemoteProviderModels(s.settingsDraft.ModelProviders[idx])
			})
		})

		if len(prov.Models) >= 4 || strings.TrimSpace(s.mp.modelFilter) != "" {
			field.Input(c.Key("mp-model-filter-"+provID), &s.mp.modelFilter, field.InputProps{
				Placeholder: s.tr("Search models…"),
				Size:        ltheme.Small,
			}).FillWidth()
		}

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

		// Manual Add Model Form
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
					}).Grow(2).MinWidth(130)
				}
				nameField := func() {
					field.Input(c.Key("mp-new-mname-"+provID), &s.mp.newModelName, field.InputProps{
						Placeholder: s.tr("Display name (optional)"),
						Size:        ltheme.Small,
					}).Grow(2).MinWidth(110)
				}
				ctxField := func() {
					field.Input(c.Key("mp-new-mctx-"+provID), &s.mp.newModelCtx, field.InputProps{
						Placeholder: s.tr("Context (e.g. 128000)"),
						Size:        ltheme.Small,
					}).Width(120)
				}
				maxField := func() {
					field.Input(c.Key("mp-new-mmax-"+provID), &s.mp.newModelMaxTok, field.InputProps{
						Placeholder: s.tr("Max output (e.g. 16384)"),
						Size:        ltheme.Small,
					}).Width(125)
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
		var visible []int
		for i, m := range prov.Models {
			if (s.mp.modelScope == "enabled" && !m.Enabled) || (s.mp.modelScope == "groups" && !m.IsRoutingGroup()) {
				continue
			}
			if modelCatalogMatches(mq, m.ID, m.Name, m.OwnedBy) {
				visible = append(visible, i)
			}
		}
		renderModel := func(mIdx int) {
			m := prov.Models[mIdx]
			effAgents := m.EffectiveAgents(*prov)
			isEditing := s.mp.editingModelIdx == mIdx+1

			ui.Column(c.Key(fmt.Sprintf("mp-model-wrap-%s-%d", provID, mIdx))).FillWidth().Gap(0).Radius(9).
				Background(settingsGlassTint(p, 0.44, 0.36)).Border(1, func() ui.Color {
				if isEditing {
					return p.Accent.Alpha(0.45)
				}
				return p.BorderSubtle
			}()).Children(func() {
				ui.Row(c.Key(fmt.Sprintf("mp-model-%s-%d", provID, mIdx))).FillWidth().
					Padding(8, 10).Gap(8).AlignItems(ui.Center).Children(func() {
					nebulaToggleSwitch(c, p, fmt.Sprintf("mp-m-en-%s-%d", provID, mIdx), m.Name, m.Enabled, false, func(next bool) {
						s.settingsDraft.ModelProviders[idx].Models[mIdx].Enabled = next
					})
					modelLogo(c, logoRT, provID+"/"+m.ID, 16)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Row(c).Gap(5).AlignItems(ui.Center).Children(func() {
							nameCol := p.Text
							if !m.Enabled {
								nameCol = p.TextSubtle
							}
							ui.Text(c, m.Name).FontSize(12.5).FontWeight(580).TextColor(nameCol).SingleLine().Ellipsis("…").MinWidth(0)
							if m.IsRoutingGroup() {
								ui.Text(c, s.tr("Group")).FontSize(9.5).FontWeight(600).TextColor(p.Accent).
									Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
							}
							if api == domain.ProviderAPIMagpie && m.PrefersAnthropicNative() {
								ui.Text(c, "Anthropic").FontSize(9.5).FontWeight(560).TextColor(p.TextMuted).
									Padding(1, 5).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
							}
							if m.ContextWindow > 0 {
								ui.Text(c, formatModelContextBadge(logoRT, domain.ModelInfo{
									ID:            m.ID,
									ContextWindow: &domain.ContextWindowInfo{Default: m.ContextWindow},
								})).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).
									Padding(1, 5).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
							}
							if len(m.Efforts) > 0 {
								ui.Text(c, fmt.Sprintf(s.tr("%d levels"), len(m.Efforts))).FontSize(9.5).TextColor(p.Accent).
									Padding(1, 5).Radius(4).Background(p.AccentSurface.Alpha(0.75)).SingleLine().Shrink(0)
							}
						})
						ui.Text(c, provID+"/"+m.ID).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					})

					if !narrow {
						s.renderSmallTogglePill(c, p, fmt.Sprintf("mp-m-rs-%s-%d", provID, mIdx), s.tr("Reasoning"), m.Reasoning, func() {
							next := !s.settingsDraft.ModelProviders[idx].Models[mIdx].Reasoning
							s.settingsDraft.ModelProviders[idx].Models[mIdx].Reasoning = next
							if !next {
								s.settingsDraft.ModelProviders[idx].Models[mIdx].Efforts = nil
							}
						})
					}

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

					editBtn := ui.ButtonBase(c.Key(fmt.Sprintf("mp-m-ed-%s-%d", provID, mIdx))).Label(s.tr("Edit model parameters")).
						Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if isEditing {
						editBtn.Background(p.AccentSurface)
					} else if editBtn.Hovered() {
						editBtn.Background(settingsGlassHoverBg(p))
					}
					editBtn.Children(func() {
						icCol := p.TextMuted
						if isEditing {
							icCol = p.Accent
						}
						ui.Icon(c, kubai.SlidersHorizontal()).FontSize(11.5).TextColor(icCol)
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
						Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if rmBtn.Hovered() {
						rmBtn.Background(p.DangerSurface)
					}
					rmBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(12).TextColor(p.TextMuted)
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

				if isEditing {
					s.renderInlineModelParamEditor(c, p, idx, mIdx, narrow)
				}
			})
		}
		switch {
		case len(visible) == 0:
			ui.Text(c, s.tr("No matching models")).FontSize(12).TextColor(p.TextSubtle).Padding(10, 4)
		case len(visible) <= 12:
			ui.Column(c).FillWidth().Gap(6).Children(func() {
				for _, i := range visible {
					renderModel(i)
				}
			})
		default:
			s.mp.providerModels.Key = func(i int) any { return prov.Models[visible[i]].ID }
			ui.List(c.Key("mp-provider-models-"+provID), &s.mp.providerModels, len(visible), func(i int) {
				renderModel(visible[i])
				ui.Box(c).Height(6)
			}).FillWidth().Height(420)
		}
	})
}

func (s *desktop) renderInlineModelParamEditor(c *ui.Context, p palette, provIdx, mIdx int, narrow bool) {
	prov := &s.settingsDraft.ModelProviders[provIdx]
	m := &prov.Models[mIdx]
	keyBase := fmt.Sprintf("mp-medit-%s-%d", prov.ID, mIdx)

	ui.Column(c.Key(keyBase)).FillWidth().Padding(9, 12, 11, 12).Gap(8).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Background(settingsGlassTrackBg(p)).Children(func() {
		nameField := func() {
			ui.Column(c).Grow(2).MinWidth(120).Gap(3).Children(func() {
				ui.Text(c, s.tr("Display name")).FontSize(10.5).FontWeight(560).TextColor(p.TextSubtle)
				field.Input(c.Key(keyBase+"-name"), &m.Name, field.InputProps{
					Placeholder: m.ID,
					Size:        ltheme.Small,
				}).FillWidth()
			})
		}
		ctxField := func() {
			ui.Column(c).Grow(1).MinWidth(100).Gap(3).Children(func() {
				ui.Text(c, s.tr("Context window")).FontSize(10.5).FontWeight(560).TextColor(p.TextSubtle)
				in := field.Input(c.Key(keyBase+"-ctx"), &s.mp.editModelCtx, field.InputProps{
					Placeholder: "128000",
					Size:        ltheme.Small,
				}).FillWidth()
				_ = in
				if raw := strings.TrimSpace(s.mp.editModelCtx); raw == "" {
					m.ContextWindow = 0
				} else if parsed, err := strconv.ParseInt(strings.ReplaceAll(raw, "_", ""), 10, 64); err == nil && parsed > 0 {
					m.ContextWindow = parsed
				}
			})
		}
		maxField := func() {
			ui.Column(c).Grow(1).MinWidth(100).Gap(3).Children(func() {
				ui.Text(c, s.tr("Max output tokens")).FontSize(10.5).FontWeight(560).TextColor(p.TextSubtle)
				field.Input(c.Key(keyBase+"-max"), &s.mp.editModelMaxTok, field.InputProps{
					Placeholder: "16384",
					Size:        ltheme.Small,
				}).FillWidth()
				if raw := strings.TrimSpace(s.mp.editModelMaxTok); raw == "" {
					m.MaxTokens = 0
				} else if parsed, err := strconv.ParseInt(strings.ReplaceAll(raw, "_", ""), 10, 64); err == nil && parsed > 0 {
					m.MaxTokens = parsed
				}
			})
		}
		if narrow {
			nameField()
			ui.Row(c).FillWidth().Gap(8).Children(func() {
				ctxField()
				maxField()
			})
		} else {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Start).Children(func() {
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
			ui.Text(c, s.tr("Efforts:")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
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
		if q == "" || strings.Contains(strings.ToLower(fm.ID), q) || strings.Contains(strings.ToLower(fm.Name), q) {
			visible = append(visible, fm)
		}
	}

	ui.Column(c.Key("mp-fetched-drawer")).FillWidth().Padding(10, 12).Gap(8).Radius(10).
		Background(p.AccentSurface.Alpha(0.45)).Border(1, p.Accent.Alpha(0.30)).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
			ui.Text(c, fmt.Sprintf(s.tr("Fetched %d models"), len(s.mp.fetched))).
				FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
			field.Input(c.Key("mp-fetch-filter"), &s.mp.fetchFilter, field.InputProps{
				Placeholder: s.tr("Filter fetched models…"),
				Size:        ltheme.Small,
			}).Grow(1).MinWidth(100)
			settingsGlassButton(c, p, "mp-fetch-import-all", s.tr("Import all"), kubai.Plus(), true, false, len(visible) == 0, func() {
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
			ui.Text(c, s.tr("No matching models")).FontSize(11.5).TextColor(p.TextSubtle).Padding(4, 6)
		} else {
			s.mp.fetchedList.Key = func(i int) any { return visible[i].ID }
			ui.List(c.Key("mp-fetched-scroll"), &s.mp.fetchedList, len(visible), func(i int) {
				fm := visible[i]
				added := existing[strings.ToLower(fm.ID)]
				ui.Row(c.Key("mp-fm-"+fm.ID)).FillWidth().Padding(5, 8).Gap(8).Radius(7).AlignItems(ui.Center).
					Background(settingsGlassTint(p, 0.55, 0.45)).Border(1, p.BorderSubtle).Children(func() {
					modelLogo(c, logoRT, prov.ID+"/"+fm.ID, 14)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							ui.Text(c, fm.Name).FontSize(12).FontWeight(550).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
							if fm.IsRoutingGroup() {
								ui.Text(c, s.tr("Group")).FontSize(9.5).FontWeight(580).TextColor(p.Accent).
									Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
							}
							if fm.ContextWindow > 0 {
								ui.Text(c, formatModelContextBadge(logoRT, domain.ModelInfo{
									ID:            fm.ID,
									ContextWindow: &domain.ContextWindowInfo{Default: fm.ContextWindow},
								})).Font(p.CodeFont).FontSize(9.5).TextColor(p.TextSubtle).
									Padding(1, 4).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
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
				ui.Box(c).Height(3)
			}).FillWidth().Height(min(208, float32(len(visible)*45)))
		}
	})
}
