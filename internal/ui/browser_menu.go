package ui

import (
	"fmt"

	"vortex/internal/app"
	"vortex/internal/browser"
	"vortex/internal/browser/policy"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
)

func (s *desktop) browserPopoverWidth(width float32) float32 {
	if s.browserSurface != nil {
		w, _, _ := s.browserSurface.preferredViewport()
		return min(width, max(1, w-12))
	}
	return width
}

func (s *desktop) styleBrowserPopover(c *ui.Context, p palette, panel ui.Element, width, padding float32) {
	bypass := s.themeWave.active || s.workbench.stageAnim.active
	material := liquidPopoverMaterialAlpha(p, 0.91, 0.94, 0.44, bypass)
	// Browser popovers sit over arbitrary webpage colors. Keep enough tint for contrast.
	minTint := p.PanelOpaque.Alpha(0.84)
	if material.Glass.Tint.A < minTint.A {
		material.Glass.Tint = minTint
	}
	panel.Width(s.browserPopoverWidth(width)).MinWidth(0).Padding(padding).Radius(14).
		Material(material).Border(1, liquidGlassBorder(p)).
		Shadow(0, 16, 40, 0, liquidGlassShadow(p)).TextColor(p.Text)
	if !s.reduceMotion(c) {
		panel.Transition(motion.Popup())
	}
}

func browserMenuDivider(c *ui.Context, p palette) {
	ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
}

func (s *desktop) browserMenuItem(c *ui.Context, p palette, m ui.MenuParts, label, hotkey string, icon *ui.SVG, disabled bool, onClick func()) {
	item := m.Item()
	renderLiquidMenuItem(c, item, overlay.MenuItem{
		Label: s.tr(label), Hotkey: hotkey, Icon: icon, Disabled: disabled,
	}, p)
	if item.Clicked() && !disabled {
		onClick()
	}
}

func (s *desktop) browserToolbarMenu(c *ui.Context, p palette, t domain.Thread, v *browserView, tab *browser.TabRecord) {
	m := ui.MenuBase(c.Key("bnav-menu"), &v.menuOpen)
	label := s.tr("More options")
	trigger := m.Trigger.Label(label).Size(28, 28).Radius(8).Center().Shrink(0)
	fg := styleBrowserChromeButton(trigger, p, m.Open(), s.reduceMotion(c))
	trigger.Children(func() { ui.Icon(c, kubai.Ellipsis()).FontSize(14).TextColor(fg) })
	if m.Open() {
		v.findOpen, v.site.open = false, false
	}

	var tabID uint64
	var url string
	zoom := 1.0
	private, pinned, muted := false, false, false
	if tab != nil {
		tabID, url = tab.Snapshot.TabID, tab.Snapshot.URL
		private, pinned, muted = tab.Snapshot.Context.Kind == "private", tab.Pinned, tab.Snapshot.Muted
		if tab.Snapshot.Zoom > 0 {
			zoom = tab.Snapshot.Zoom
		}
	}
	_, hasOrigin := policy.DestinationOrigin(url)
	hasPage := tab != nil && !isBrowserNewTabURL(url)
	m.Popup(func(panel ui.Element) {
		panel.AttachTo(trigger, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(5, 0, 0, 0).AttachedOrigin().Label(label)
		s.styleBrowserPopover(c, p, panel.Clip(), 264, 5)
		menuItem := func(label, hotkey string, icon *ui.SVG, disabled bool, run func()) {
			s.browserMenuItem(c, p, m, label, hotkey, icon, disabled, run)
		}
		menuItem("New Tab", "Ctrl+T", kubai.Plus(), false, func() {
			v.library.page = ""
			s.openBrowserNewTab(t.ID, v, false)
		})
		menuItem("New Private Tab", "Ctrl+Shift+N", kubai.ShieldCheck(), false, func() {
			v.library.page = ""
			s.openBrowserNewTab(t.ID, v, true)
		})
		menuItem("Reopen closed tab", "Ctrl+Shift+T", kubai.History(), false, func() { s.reopenBrowserTab(t.ID, v) })
		menuItem("Search tabs", "", kubai.PanelsTopLeft(), len(v.tabs) == 0, func() {
			s.openBrowserLibrary(t.ID, v, "tabs")
		})
		browserMenuDivider(c, p)
		menuItem("History", "Ctrl+H", kubai.History(), false, func() { s.openBrowserLibrary(t.ID, v, "history") })
		menuItem("Downloads", "Ctrl+J", kubai.Download(), false, func() { s.openBrowserLibrary(t.ID, v, "downloads") })
		menuItem("Bookmarks", "", kubai.Star(), false, func() { s.openBrowserLibrary(t.ID, v, "bookmarks") })
		menuItem("Bookmark this page", "Ctrl+D", kubai.Star(), !hasOrigin, func() {
			s.saveBrowserBookmark(t.ID, v, *tab)
		})
		browserMenuDivider(c, p)
		m.Group(func(group ui.Element) {
			group.Label(s.tr("Zoom")).Shrink(0).FillWidth().Padding(0, 6, 0, 9).Gap(4).Height(33).AlignItems(ui.Center)
			ui.Icon(c, kubai.ZoomIn()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, s.tr("Zoom")).FontSize(12.5).FontWeight(500).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
			for _, step := range []struct {
				direction int
				label     string
				icon      *ui.SVG
			}{
				{-1, "Zoom out", kubai.ZoomOut()},
				{0, "Reset zoom", nil},
				{1, "Zoom in", kubai.ZoomIn()},
			} {
				item := m.Item().KeepOpen().Label(s.tr(step.label)).Disabled(!hasPage).
					Height(25).MinWidth(26).Padding(0, 4).Radius(7).Center().Shrink(0)
				fg := styleBrowserChromeButton(item, p, item.Highlighted() && hasPage, s.reduceMotion(c))
				if !hasPage {
					fg = p.IconMuted.Alpha(0.40)
				}
				item.Children(func() {
					if step.icon != nil {
						ui.Icon(c, step.icon).FontSize(13).TextColor(fg)
					} else {
						ui.Text(c, fmt.Sprintf("%d%%", int(zoom*100+0.5))).Font(p.CodeFont).
							FontFeatures("tnum").FontSize(11).FontWeight(560).TextColor(fg).SingleLine()
					}
				})
				if item.Clicked() && hasPage {
					s.browserTabZoom(t.ID, v, tabID, step.direction)
				}
			}
		})
		menuItem("Find in page", "Ctrl+F", kubai.Search(), !hasPage, func() {
			v.library.page, v.findOpen = "", true
		})
		menuItem("Copy link", "", kubai.Copy(), !hasOrigin, func() {
			c.WriteClipboard(url)
			s.pushInfoToast(s.tr("Link copied"))
		})
		extra := m.SubmenuItem()
		renderLiquidMenuItem(c, extra, overlay.MenuItem{
			Label: s.tr("Page actions"), Icon: kubai.FileText(), Extra: "›",
		}, p)
		m.Submenu(extra, func(sub ui.Element) {
			s.styleBrowserPopover(c, p, sub.Clip(), 248, 5)
			pin, mute := "Pin tab", "Mute tab"
			if pinned {
				pin = "Unpin tab"
			}
			if muted {
				mute = "Unmute tab"
			}
			menuItem(pin, "", kubai.Pin(), tab == nil, func() {
				s.mutateBrowserLibrary(t.ID, v, "browser.pin_tab", app.BrowserPinParams{TabID: tabID, Pinned: !pinned})
			})
			menuItem(mute, "", kubai.Settings(), !hasPage || !v.engine.CEF, func() {
				s.browserNativeAction(v, tabID, "set_muted", !muted)
			})
			menuItem("Full screen", "F11", kubai.Maximize2(), !hasPage, func() {
				v.library.page = ""
				s.toggleBrowserFullscreen(t.ID, v, tabID)
			})
			browserMenuDivider(c, p)
			menuItem("Print page", "Ctrl+P", kubai.FileText(), !hasPage || !v.engine.CEF, func() {
				s.browserNativeAction(v, tabID, "print", false)
			})
			menuItem("Save page as PDF", "", kubai.Download(), !hasPage, func() { s.saveBrowserPDF(v, *tab) })
			menuItem("Developer tools", "F12", kubai.Code(), !hasPage || !v.engine.CEF, func() {
				s.browserNativeAction(v, tabID, "dev_tools", false)
			})
		})
		browserMenuDivider(c, p)
		menuItem("Open in external browser", "", kubai.ExternalLink(), !hasOrigin, func() { openExternalURL(url) })
		menuItem("Open in Google Chrome", "", kubai.Globe(), hasPage && !hasOrigin, func() {
			var urls []string
			if hasOrigin {
				urls = append(urls, url)
			}
			s.openChrome(v, urls, private)
		})
		var urls []string
		for _, candidate := range v.tabs {
			if (candidate.Snapshot.Context.Kind == "private") == private {
				if _, ok := policy.DestinationOrigin(candidate.Snapshot.URL); ok {
					urls = append(urls, candidate.Snapshot.URL)
				}
			}
		}
		if len(urls) > 1 {
			menuItem("Open session tabs in Google Chrome", "", kubai.Globe(), false, func() {
				s.openChrome(v, urls, private)
			})
		}
	})
}
