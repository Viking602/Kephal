package ui

import (
	"fmt"
	"strings"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func (s *desktop) settingsModelCatalogButton(c *ui.Context, p palette) {
	label := s.tr("All models")
	active := s.mp.selectedID == modelCatalogID
	btn := ui.ButtonBase(c.Key("mp-rail-catalog")).Label(label).FillWidth().Height(34).
		Padding(0, 10).Gap(8).Radius(9).AlignItems(ui.Center).Cursor(ui.CursorPointer)
	styleGlassOptionRow(btn, p, active, btn.Hovered() || btn.Focused())
	btn.Children(func() {
		ui.Icon(c, kubai.Layers()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
		ui.Text(c, label).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine()
	}).OnClick(func() { s.selectModelProvider(modelCatalogID) })
}

func (s *desktop) settingsAgentModelCatalog(c *ui.Context, p palette) {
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

	s.settingsFlatGroup(c, p, fmt.Sprintf("%s (%d)", s.tr("All models"), len(rows)), func() {
		ui.Column(c).FillWidth().Padding(12).Gap(9).Children(func() {
			ui.Row(c).FillWidth().Wrap().Gap(5).Children(func() {
				s.renderSmallTogglePill(c, p, "mp-catalog-all", s.tr("All"), s.mp.catalogAgent == "", func() {
					s.mp.catalogAgent = ""
				})
				for _, desc := range runtimes {
					rt := desc.ID
					s.renderSmallTogglePill(c, p, "mp-catalog-agent-"+rt, runtimeName(rt), s.mp.catalogAgent == rt, func() {
						s.mp.catalogAgent = rt
					})
				}
			})
			field.Input(c.Key("mp-catalog-query"), &s.mp.catalogQuery, field.InputProps{
				Placeholder: s.tr("Search models…"),
				Size:        ltheme.Small,
			}).FillWidth()
			if len(rows) == 0 {
				label := s.tr("No matching models")
				if query == "" {
					label = s.tr("No models available for the selected agents.")
					if s.probing {
						label = s.tr("Loading…")
					}
				}
				ui.Text(c, label).FontSize(12).TextColor(p.TextMuted).Padding(6, 0)
				return
			}
			s.mp.catalogList.Key = func(i int) any { return rows[i].runtime + "\x00" + rows[i].model.ID }
			ui.List(c.Key("mp-agent-catalog-list"), &s.mp.catalogList, len(rows), func(i int) {
				row := rows[i]
				detail := row.model.ID
				if row.model.CustomProviderID != "" && row.model.Description != "" {
					detail += " · " + row.model.Description
				}
				s.modelCatalogRow(c, p, row.runtime, row.model.ID, row.model.Name, detail, func() {
					s.miniAgentBadge(c, p, row.runtime)
					if !s.probes[row.runtime].Available {
						ui.Text(c, s.tr("Unavailable")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
				})
			}).FillWidth().Height(min(420, float32(len(rows)*45)))
		})
	})
}

func modelCatalogMatches(q string, fields ...string) bool {
	for _, value := range fields {
		if strings.Contains(strings.ToLower(value), q) {
			return true
		}
	}
	return false
}

func (s *desktop) modelCatalogRow(c *ui.Context, p palette, rt, id, name, detail string, trailing func()) {
	if name == "" {
		name = id
	}
	ui.Row(c).FillWidth().Height(40).Padding(0, 9).Gap(8).AlignItems(ui.Center).
		Radius(8).Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
		modelLogo(c, rt, id, 15)
		ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
			ui.Text(c, name).FontSize(12.5).FontWeight(570).TextColor(p.Text).SingleLine().Ellipsis("…")
			ui.Text(c, detail).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
		})
		if trailing != nil {
			trailing()
		}
	})
	ui.Box(c).Height(5)
}

func (s *desktop) settingsLocalMagpieCatalog(c *ui.Context, p palette) {
	st := s.mp.magpieStatus
	var models []domain.CustomModelEntry
	status := s.tr("Not running")
	var note string
	switch {
	case s.mp.magpieDetecting:
		status = s.tr("Probing")
	case st != nil && st.Running:
		status = s.tr("Running")
		models = st.Models
		if len(models) == 0 && st.Error == "" {
			note = s.tr("Enable chat models in Magpie, then refresh the list.")
		}
	case st != nil && st.Installed:
		note = s.tr("Start Magpie, then refresh to discover its models.")
	default:
		note = s.tr("Start Magpie locally or configure a gateway address.")
	}
	if st != nil && st.Running && st.Error != "" {
		note = st.Error
	}

	s.settingsFlatGroup(c, p, s.tr("Magpie Multi-Protocol Gateway"), func() {
		ui.Column(c).FillWidth().Padding(12).Gap(9).Children(func() {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
				runtimeLogoTinted(c, "magpie", 16, p.Text)
				ui.Text(c, s.defaultMagpieBaseURL()).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
				s.renderConnectedStatusPill(c, p, st != nil && st.Running && st.Error == "" && !s.mp.magpieDetecting, status)
				ui.Spacer(c)
				settingsGlassButton(c, p, "mp-local-refresh", s.tr("Refresh models"), kubai.RefreshCw(), true, s.mp.magpieDetecting, !s.connected, s.detectLocalMagpieAsync)
			})
			if note != "" {
				ui.Text(c, note).FontSize(12).TextColor(p.TextMuted).Wrap()
			}
			ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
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
			if len(models) == 0 {
				return
			}
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
				ui.Text(c, fmt.Sprintf(s.tr("%d models"), len(models))).FontSize(12).TextColor(p.TextMuted)
				for _, rt := range domain.RuntimeIDsSupportingProviderAPI(domain.ProviderAPIMagpie) {
					s.miniAgentBadge(c, p, rt)
				}
			})
			field.Input(c.Key("mp-local-filter"), &s.mp.modelFilter, field.InputProps{
				Placeholder: s.tr("Search models…"),
				Size:        ltheme.Small,
			}).FillWidth()
			query := strings.ToLower(strings.TrimSpace(s.mp.modelFilter))
			var visible []domain.CustomModelEntry
			for _, m := range models {
				if modelCatalogMatches(query, m.Name, m.ID, m.OwnedBy) {
					visible = append(visible, m)
				}
			}
			if len(visible) == 0 {
				ui.Text(c, s.tr("No matching models")).FontSize(12).TextColor(p.TextMuted)
				return
			}
			s.mp.catalogList.Key = func(i int) any { return visible[i].ID }
			ui.List(c.Key("mp-local-catalog-list"), &s.mp.catalogList, len(visible), func(i int) {
				m := visible[i]
				s.modelCatalogRow(c, p, "magpie", m.ID, m.Name, m.ID, nil)
			}).FillWidth().Height(min(360, float32(len(visible)*45)))
		})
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
