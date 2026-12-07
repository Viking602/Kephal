package ui

import (
	"fmt"

	"kephal/internal/app"
	"kephal/internal/browser/policy"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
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

func (s *desktop) styleBrowserPopover(panel ui.Element, width, padding float32) {
	panel.MaterialFunc(func() ui.Material {
		p := s.pal()
		material := liquidPopoverMaterialAlpha(p, 0.91, 0.94, 0.44, s.stageAnimActive())
		// Browser popovers sit over arbitrary webpage colors. Keep enough tint for contrast.
		minTint := p.PanelOpaque.Alpha(0.84)
		if material.Glass.Tint.A < minTint.A {
			material.Glass.Tint = minTint
		}
		return material
	})
	panel.Style(
		style.Width(s.browserPopoverWidth(width)),
		style.MinWidth(0),
		style.Padding(padding),
		style.Radius(14),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			tr := style.Attr{}
			if !s.reduceMotion() {
				tr = motion.Popup()
			}
			return style.Of(
				style.BorderColor(liquidGlassBorder(p)),
				style.Shadow(style.BoxShadow{X: 0, Y: 16, Blur: 40, Spread: 0, Color: liquidGlassShadow(p)}),
				style.TextColor(p.Text),
				tr,
			)
		}),
	)
}

func browserMenuDivider(pal func() palette) {
	ui.Box().Style(
		style.Width(style.Fill),
		style.Height(1),
		style.Margin(4, 6),
		style.Background(func() style.Color { return pal().BorderSubtle }),
	)
}

func (s *desktop) browserMenuItem(m *ui.MenuParts, label, hotkey string, icon *ui.SVG, disabled bool, onClick func()) {
	item := m.Item()
	renderLiquidMenuItem(item, overlay.MenuItem{
		Label: s.tr(label), Hotkey: hotkey, Icon: icon, Disabled: disabled,
	}, s.pal)
	if !disabled && onClick != nil {
		item.OnClick(onClick)
	}
}

func (s *desktop) browserToolbarMenu(t domain.Thread, v *browserView) {
	c := ui.Current()
	rx := v.rxInit()
	m := ui.MenuBase(rx.menuOpen)
	m.Trigger.Key("bnav-menu").Label(s.trSig("More options")).Style(
		style.Width(28),
		style.Height(28),
		style.Radius(8),
		style.Align(style.Center),
		style.Justify(style.Center),
		style.NoShrink(true),
		browserChromeButtonStyle(s.pal, rx.menuOpen.Get, nil, s.reduceMotion),
	).Children(func() {
		ui.Icon(kubai.Ellipsis()).Style(style.FontSize(14))
	})

	menuOpenInit := false
	ui.Watch(rx.menuOpen.Get, func(open, _ bool) {
		if !menuOpenInit {
			menuOpenInit = true
			v.menuOpen = open
			return
		}
		v.menuOpen = open
		if open {
			v.setFindOpen(false)
			v.setSiteOpen(false)
		}
		s.bumpBrowserView(t.ID, v)
	})

	m.Popup(func(panel ui.Element) {
		panel.Label(s.trSig("More options")).Style(style.Overflow(style.Clip))
		s.styleBrowserPopover(panel, 264, 5)

		tab, hasTab := s.activeBrowserTab(v)
		var tabID uint64
		var url string
		private, pinned, muted := false, false, false
		if hasTab {
			tabID, url = tab.Snapshot.TabID, tab.Snapshot.URL
			private, pinned, muted = tab.Snapshot.Context.Kind == "private", tab.Pinned, tab.Snapshot.Muted
		}
		_, hasOrigin := policy.DestinationOrigin(url)
		hasPage := hasTab && !isBrowserNewTabURL(url)

		menuItem := func(label, hotkey string, icon *ui.SVG, disabled bool, run func()) {
			s.browserMenuItem(m, label, hotkey, icon, disabled, run)
		}
		menuItem("New Tab", "Ctrl+T", kubai.Plus(), false, func() {
			v.setLibraryPage("")
			s.bumpBrowserView(t.ID, v)
			s.openBrowserNewTab(t.ID, v, false)
		})
		menuItem("New Private Tab", "Ctrl+Shift+N", kubai.ShieldCheck(), false, func() {
			v.setLibraryPage("")
			s.bumpBrowserView(t.ID, v)
			s.openBrowserNewTab(t.ID, v, true)
		})
		menuItem("Reopen closed tab", "Ctrl+Shift+T", kubai.History(), false, func() { s.reopenBrowserTab(t.ID, v) })
		menuItem("Search tabs", "", kubai.PanelsTopLeft(), len(v.tabs) == 0, func() {
			s.openBrowserLibrary(t.ID, v, "tabs")
		})
		browserMenuDivider(s.pal)
		menuItem("History", "Ctrl+H", kubai.History(), false, func() { s.openBrowserLibrary(t.ID, v, "history") })
		menuItem("Downloads", "Ctrl+J", kubai.Download(), false, func() { s.openBrowserLibrary(t.ID, v, "downloads") })
		menuItem("Bookmarks", "", kubai.Star(), false, func() { s.openBrowserLibrary(t.ID, v, "bookmarks") })
		menuItem("Bookmark this page", "Ctrl+D", kubai.Star(), !hasOrigin, func() {
			s.saveBrowserBookmark(t.ID, v, tab)
		})
		browserMenuDivider(s.pal)
		m.Group(func(group ui.Element) {
			group.Label(s.trSig("Zoom")).Style(
				style.NoShrink(true),
				style.Width(style.Fill),
				style.Padding(0, 6, 0, 9),
				style.Gap(4),
				style.Height(33),
				style.Align(style.Center),
			)
			ui.Icon(kubai.ZoomIn()).Style(
				style.FontSize(13.5),
				style.TextColor(func() style.Color { return s.pal().IconMuted }),
				style.NoShrink(true),
			)
			ui.Text(s.trSig("Zoom")).Style(
				style.FontSize(12.5),
				style.FontWeight(500),
				style.TextColor(func() style.Color { return s.pal().Text }),
				style.Grow(1),
				style.MinWidth(0),
				style.SingleLine(true),
			)
			for _, step := range []struct {
				direction int
				label     string
				icon      *ui.SVG
			}{
				{-1, "Zoom out", kubai.ZoomOut()},
				{0, "Reset zoom", nil},
				{1, "Zoom in", kubai.ZoomIn()},
			} {
				dir := step.direction
				item := m.Item().KeepOpen().Label(s.trSig(step.label)).Disabled(!hasPage).Style(
					style.Height(25),
					style.MinWidth(26),
					style.Padding(0, 4),
					style.Radius(7),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.NoShrink(true),
					browserChromeButtonStyle(s.pal, nil, func() bool { return !hasPage }, s.reduceMotion),
				)
				item.Children(func() {
					if step.icon != nil {
						ui.Icon(step.icon).Style(style.FontSize(13))
					} else {
						ui.Text(func() string {
							_ = s.browserStateRev(t.ID, v)
							z := 1.0
							if cur, ok := s.activeBrowserTab(v); ok && cur.Snapshot.Zoom > 0 {
								z = cur.Snapshot.Zoom
							}
							return fmt.Sprintf("%d%%", int(z*100+0.5))
						}).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontFeatures("tnum"),
							style.FontSize(11),
							style.FontWeight(560),
							style.SingleLine(true),
						)
					}
				})
				if hasPage {
					item.OnClick(func() {
						s.browserTabZoom(t.ID, v, tabID, dir)
					})
				}
			}
		})
		menuItem("Find in page", "Ctrl+F", kubai.Search(), !hasPage, func() {
			v.setLibraryPage("")
			v.setFindOpen(true)
			s.bumpBrowserView(t.ID, v)
		})
		menuItem("Copy link", "", kubai.Copy(), !hasOrigin, func() {
			c.Clipboard().SetText(url)
			s.pushInfoToast(s.tr("Link copied"))
		})
		extra := m.Submenu()
		renderLiquidMenuItem(extra.Trigger, overlay.MenuItem{
			Label: s.tr("Page actions"), Icon: kubai.FileText(), Extra: "›",
		}, s.pal)
		extra.Popup(func(sub ui.Element) {
			sub.Style(style.Overflow(style.Clip))
			s.styleBrowserPopover(sub, 248, 5)
			subItem := func(label, hotkey string, icon *ui.SVG, disabled bool, run func()) {
				s.browserMenuItem(extra, label, hotkey, icon, disabled, run)
			}
			pin, mute := "Pin tab", "Mute tab"
			if pinned {
				pin = "Unpin tab"
			}
			if muted {
				mute = "Unmute tab"
			}
			subItem(pin, "", kubai.Pin(), !hasTab, func() {
				s.mutateBrowserLibrary(t.ID, v, "browser.pin_tab", app.BrowserPinParams{TabID: tabID, Pinned: !pinned})
			})
			subItem(mute, "", kubai.Settings(), !hasPage || !v.engine.CEF, func() {
				s.browserNativeAction(v, tabID, "set_muted", !muted)
			})
			subItem("Full screen", "F11", kubai.Maximize2(), !hasPage, func() {
				v.setLibraryPage("")
				s.bumpBrowserView(t.ID, v)
				s.toggleBrowserFullscreen(t.ID, v, tabID)
			})
			browserMenuDivider(s.pal)
			subItem("Print page", "Ctrl+P", kubai.FileText(), !hasPage || !v.engine.CEF, func() {
				s.browserNativeAction(v, tabID, "print", false)
			})
			subItem("Save page as PDF", "", kubai.Download(), !hasPage, func() { s.saveBrowserPDF(v, tab) })
			subItem("Developer tools", "F12", kubai.Code(), !hasPage || !v.engine.CEF, func() {
				s.browserNativeAction(v, tabID, "dev_tools", false)
			})
		})
		browserMenuDivider(s.pal)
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
	}, ui.Placement{Side: ui.SideBottom, Align: style.End, Offset: 5})
}
