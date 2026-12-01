package ui

import (
	"fmt"
	"strings"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func (s *desktop) settingsAgentModelCatalog(c *ui.Context, p palette, narrow bool) {
	type modelRow struct {
		runtime string
		model   domain.ModelInfo
	}
	query := strings.ToLower(strings.TrimSpace(s.mp.catalogQuery))
	runtimes := domain.RegisteredRuntimes()
	var rows []modelRow
	for _, desc := range runtimes {
		if s.mp.catalogAgent != "" && s.mp.catalogAgent != desc.ID {
			continue
		}
		for _, m := range s.runtimeModels(desc.ID) {
			if modelCatalogMatches(query, m.Name, m.ID, m.ResolvedID, m.Description, desc.Name) {
				rows = append(rows, modelRow{desc.ID, m})
			}
		}
	}

	// Clean search + segmented runtime filter bar (matches Extensions tab grammar)
	segLabels := make([]string, 0, len(runtimes)+1)
	segIDs := make([]string, 0, len(runtimes)+1)
	segLabels = append(segLabels, s.tr("All"))
	segIDs = append(segIDs, "")
	activeSeg := 0
	for i, desc := range runtimes {
		segLabels = append(segLabels, runtimeShortName(desc.ID))
		segIDs = append(segIDs, desc.ID)
		if s.mp.catalogAgent == desc.ID {
			activeSeg = i + 1
		}
	}

	ui.Row(c.Key("mp-catalog-bar")).FillWidth().Gap(10).AlignItems(ui.Center).Wrap().Children(func() {
		ui.Box(c).Grow(1).MinWidth(220).Children(func() {
			s.mpSearchBar(c, p, "mp-catalog-query", &s.mp.catalogQuery, s.tr("Search models…"), 32)
		})
		settingsGlassSegmented(c, p, "mp-catalog-agent", segLabels, activeSeg, func(idx int) {
			if idx >= 0 && idx < len(segIDs) {
				s.mp.catalogAgent = segIDs[idx]
			}
		})
	})

	s.settingsFlatGroup(c, p, fmt.Sprintf("%s (%d)", s.tr("All models"), len(rows)), func() {
		if len(rows) == 0 {
			label := s.tr("No matching models")
			if query == "" {
				label = s.tr("No models available")
				if s.probing {
					label = s.tr("Loading…")
				}
			}
			nebulaEmptyState(c, p, kubai.Layers(), label, "", "", nil)
			return
		}
		const rowH float32 = 54
		s.mp.catalogList.Key = func(i int) any { return rows[i].runtime + "\x00" + rows[i].model.ID }
		ui.List(c.Key("mp-agent-catalog-list"), &s.mp.catalogList, len(rows), func(i int) {
			row := rows[i]
			detail := row.model.ID
			if row.model.CustomProviderID != "" && row.model.Description != "" {
				detail += " · " + row.model.Description
			}
			s.modelCatalogFlatRow(c, p, row.runtime, row.model.ID, row.model.Name, detail, i+1 < len(rows), func() {
				if row.model.ContextWindow != nil && row.model.ContextWindow.Default > 0 {
					s.mpQuietBadge(c, p, formatModelContextBadge(row.runtime, row.model), false, true)
				}
				s.mpQuietAgentChip(c, p, row.runtime)
				if !s.probes[row.runtime].Available {
					s.mpQuietBadge(c, p, s.tr("Unavailable"), false, false)
				}
			})
		}).FillWidth().Height(min(460, float32(len(rows))*rowH))
	})
}

func modelCatalogMatches(q string, fields ...string) bool {
	if q == "" {
		return true
	}
	for _, value := range fields {
		if strings.Contains(strings.ToLower(value), q) {
			return true
		}
	}
	return false
}

func (s *desktop) modelCatalogFlatRow(c *ui.Context, p palette, rt, id, name, detail string, dividerBelow bool, trailing func()) {
	if name == "" {
		name = id
	}
	row := ui.Row(c).FillWidth().Height(54).Padding(0, 18).Gap(12).AlignItems(ui.Center)
	if dividerBelow {
		row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
	}
	row.Children(func() {
		s.mpModelIconTile(c, p, rt, id)
		ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
			ui.Text(c, name).FontSize(13).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…")
			ui.Text(c, detail).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
		})
		if trailing != nil {
			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(trailing)
		}
	})
}

func (s *desktop) settingsLocalMagpieCatalog(c *ui.Context, p palette, narrow bool) {
	st := s.mp.magpieStatus
	var models []domain.CustomModelEntry
	statusState := "muted"
	statusLabel := s.tr("Not running")
	var note string
	running := false

	switch {
	case s.mp.magpieDetecting:
		statusState = "accent"
		statusLabel = s.tr("Probing")
	case st != nil && st.Running:
		running = st.Error == ""
		if running {
			statusState = "ok"
			statusLabel = s.tr("Running")
		} else {
			statusState = "warn"
			statusLabel = s.tr("Not running")
		}
		models = st.Models
		if len(models) == 0 && st.Error == "" {
			note = s.tr("Enable chat models in Magpie, then refresh the list.")
		}
	case st != nil && st.Installed:
		statusState = "warn"
		note = s.tr("Start Magpie, then refresh to discover its models.")
	default:
		note = s.tr("Start Magpie locally or configure a gateway address.")
	}
	if st != nil && st.Running && st.Error != "" {
		note = st.Error
	}

	groupCount := 0
	for _, m := range models {
		if m.IsRoutingGroup() {
			groupCount++
		}
	}
	magpieAgents := domain.RuntimeIDsSupportingProviderAPI(domain.ProviderAPIMagpie)
	baseURL := s.defaultMagpieBaseURL()

	// 1. Standalone Hero Card (matching Agent Providers Hero Card)
	ui.Column(c.Key("mp-local-magpie-hero")).FillWidth().Radius(14).Clip().
		Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
		Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
		topRow := ui.Row(c).FillWidth().Padding(16, 18).Gap(14).AlignItems(ui.Center)
		if narrow {
			topRow.Column().AlignItems(ui.Stretch)
		}
		topRow.Children(func() {
			ui.Row(c).Grow(1).MinWidth(0).Gap(13).AlignItems(ui.Center).Children(func() {
				tone := ""
				if running {
					tone = "success"
				}
				s.mpBrandTile(c, p, "magpie", 42, tone)

				ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
					ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
						ui.Text(c, s.tr("Magpie Multi-Protocol Gateway")).FontSize(16).FontWeight(650).TextColor(p.Text).SingleLine()
						if st != nil && st.Version != "" {
							s.mpQuietBadge(c, p, "v"+st.Version, false, true)
						}
						s.mpStatusDotPill(c, p, statusState, statusLabel)
					})
					ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
						ui.Text(c, baseURL).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Selectable()
						action.CopyButton(c.Key("mp-local-copy-url"), baseURL, action.CopyButtonProps{Size: ltheme.Small})
						if len(models) > 0 {
							ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
							summary := fmt.Sprintf(s.tr("%d models"), len(models))
							if groupCount > 0 {
								summary = fmt.Sprintf(s.tr("%d models (%d groups)"), len(models), groupCount)
							}
							ui.Text(c, summary).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
						}
					})
				})
			})

			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Wrap().Children(func() {
				settingsGlassButton(c, p, "mp-local-configure", s.tr("Configure gateway"), kubai.Settings(), true, false, false, s.openDetectedMagpieWizard)
				if len(models) > 0 {
					lobeBtn(c, p, "mp-local-connect", s.tr("Connect all models"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.Plus(),
						Disabled: s.settingsSaving || st.Error != "",
					}).OnClick(func() {
						s.connectLocalMagpie(st)
					})
				}
			})
		})

		// Full-bleed compatible agents footer strip inside Hero (matches configured provider Hero)
		if len(magpieAgents) > 0 {
			ui.Row(c).FillWidth().Padding(10, 18).Gap(8).AlignItems(ui.Center).Wrap().
				Background(settingsGlassTint(p, 0.28, 0.24)).
				BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Text(c, s.tr("Execution agents")).FontSize(11.5).FontWeight(550).TextColor(p.TextSubtle).SingleLine()
				for _, rt := range magpieAgents {
					s.mpQuietAgentChip(c, p, rt)
				}
			})
		}
	})

	// 2. Offline / Empty State Card
	if len(models) == 0 {
		s.settingsFlatGroup(c, p, s.tr("Discovered models"), func() {
			nebulaEmptyState(c, p, kubai.Wifi(), statusLabel, note, s.tr("Refresh models"), func() {
				if s.connected && !s.mp.magpieDetecting {
					s.detectLocalMagpieAsync()
				}
			})
		})
		return
	}

	// 3. Discovered Models Card with integrated glass search, optional scope tabs & flat hairline rows
	query := strings.ToLower(strings.TrimSpace(s.mp.modelFilter))
	if groupCount == 0 && s.mp.localScope != 0 {
		s.mp.localScope = 0
	}
	var visible []domain.CustomModelEntry
	for _, m := range models {
		switch s.mp.localScope {
		case 1:
			if !m.IsRoutingGroup() {
				continue
			}
		case 2:
			if m.IsRoutingGroup() {
				continue
			}
		}
		if modelCatalogMatches(query, m.Name, m.ID, m.OwnedBy) {
			visible = append(visible, m)
		}
	}

	// Search + scope filter bar right above the models card (matches Extensions tab)
	ui.Row(c.Key("mp-local-filter-bar")).FillWidth().Gap(10).AlignItems(ui.Center).Wrap().Children(func() {
		ui.Box(c).Grow(1).MinWidth(220).Children(func() {
			s.mpSearchBar(c, p, "mp-local-filter", &s.mp.modelFilter, s.tr("Search models…"), 32)
		})
		if groupCount > 0 {
			settingsGlassSegmented(c, p, "mp-local-scope", []string{
				fmt.Sprintf("%s (%d)", s.tr("All"), len(models)),
				fmt.Sprintf("%s (%d)", s.tr("Routing groups"), groupCount),
				fmt.Sprintf("%s (%d)", s.tr("Standard models"), len(models)-groupCount),
			}, s.mp.localScope, func(idx int) {
				s.mp.localScope = idx
			})
		}
	})

	s.settingsFlatGroup(c, p, fmt.Sprintf("%s (%d)", s.tr("Discovered models"), len(visible)), func() {
		if len(visible) == 0 {
			nebulaEmptyState(c, p, kubai.Search(), s.tr("No matching models"), "", "", nil)
			return
		}
		const rowH float32 = 54
		s.mp.catalogList.Key = func(i int) any { return visible[i].ID }
		ui.List(c.Key("mp-local-catalog-list"), &s.mp.catalogList, len(visible), func(i int) {
			m := visible[i]
			s.modelCatalogFlatRow(c, p, "magpie", m.ID, m.Name, m.ID, i+1 < len(visible), func() {
				if m.IsRoutingGroup() {
					s.mpQuietBadge(c, p, s.tr("Group"), true, false)
				}
				if m.ContextWindow > 0 {
					s.mpQuietBadge(c, p, formatModelContextBadge("magpie", domain.ModelInfo{
						ID:            m.ID,
						ContextWindow: &domain.ContextWindowInfo{Default: m.ContextWindow},
					}), false, true)
				}
				if m.Reasoning {
					s.mpQuietBadge(c, p, s.tr("Reasoning"), false, false)
				}
			})
		}).FillWidth().Height(min(440, float32(len(visible))*rowH))
	})
}

func (s *desktop) connectLocalMagpie(st *app.MagpieStatus) {
	if s.settingsSaving || st == nil || !st.Running || st.Error != "" || len(st.Models) == 0 {
		return
	}
	if idx := s.configuredLocalMagpie(s.settingsDraft.ModelProviders); idx >= 0 {
		s.selectModelProvider(s.settingsDraft.ModelProviders[idx].ID)
		return
	}
	s.addAndSaveModelProvider(s.detectedMagpieProvider(st))
}
