package ui

import (
	"context"
	"fmt"
	"strings"
	"time"

	"vortex/internal/app"
	"vortex/internal/browser"
	"vortex/internal/browser/policy"
	"vortex/internal/ui/kubai"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
)

type browserSiteView struct {
	tabID    uint64
	origin   string
	open     bool
	details  bool
	busy     bool
	loaded   bool
	confirm  browser.SiteDataKind
	data     browser.SiteData
	issue    string
	revision uint64
}

func (s *desktop) browserSiteBadge(c *ui.Context, p palette, v *browserView, tab *browser.TabRecord, cp chromePalette, reduceMotion bool) {
	const badgeSize = 23
	var origin string
	var tabID uint64
	if tab != nil {
		origin, _ = policy.DestinationOrigin(tab.Snapshot.URL)
		tabID = tab.Snapshot.TabID
	}
	site := &v.site
	if site.tabID != tabID || site.origin != origin {
		*site = browserSiteView{tabID: tabID, origin: origin, revision: site.revision + 1}
	}
	if origin == "" {
		ui.Box(c.Key("bnav-site-badge")).Size(badgeSize, badgeSize).Center().Shrink(0).Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(13).TextColor(cp.navIcon)
		})
		return
	}

	secure := strings.HasPrefix(origin, "https://")
	icon := kubai.SlidersHorizontal()
	if !secure {
		icon = kubai.TriangleAlert()
	}
	anchor := ui.ButtonBase(c.Key("bnav-site-badge")).Size(badgeSize, badgeSize).Radius(5).Center().Shrink(0).
		Label(s.tr("Site information")).Expanded(site.open)
	fg := styleBrowserChromeButton(anchor, p, cp, site.open, reduceMotion)
	anchor.Children(func() { ui.Icon(c, icon).FontSize(14).TextColor(fg) }).OnClick(func() {
		site.open = !site.open
		site.details, site.confirm = false, ""
		v.menuOpen = false
	})
	ui.PopoverBase(c.Key("browser-site-popover"), anchor, &site.open, func(panel ui.Element) {
		panel.AttachTo(anchor, ui.AnchorBottomStart, ui.AnchorTopStart).AttachedOrigin().Margin(6, 0, 0, 0).
			Width(306).Padding(10).Radius(12).Background(p.SurfaceRaised).Clip().
			Border(1, p.Border).Shadow(0, 10, 28, 0, floatingDockGlassShadow(p)).TextColor(p.Text)
		if !reduceMotion {
			panel.Transition(motion.Popup())
		}
		panel.Children(func() { s.browserSitePopover(c, p, v, secure) })
	})
}

func (s *desktop) browserSitePopover(c *ui.Context, p palette, v *browserView, secure bool) {
	site := &v.site
	_, host, _ := strings.Cut(site.origin, "://")
	ui.Column(c).FillWidth().Gap(8).Children(func() {
		ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Children(func() {
			if site.details {
				ui.ButtonBase(c.Key("site-back")).Size(25, 24).Radius(6).Center().Shrink(0).
					Label(s.tr("Back")).Cursor(ui.CursorPointer).Children(func() {
					ui.Icon(c, kubai.ArrowLeft()).FontSize(13).TextColor(p.IconMuted)
				}).OnClick(func() { site.details, site.confirm = false, "" })
				ui.Text(c, s.tr("Site settings")).FontSize(13).FontWeight(600).Shrink(0)
			} else {
				ui.Icon(c, kubai.Globe()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
			}
			ui.Text(c, host).Grow(1).MinWidth(0).SingleLine().Ellipsis("…").FontSize(12.5).FontWeight(550)
		})
		ui.Box(c).Height(1).FillWidth().Background(p.BorderSubtle)
		if site.details {
			s.browserSiteSettings(c, p, v)
			return
		}
		heading, detail, icon := "Connection is not encrypted", "This site uses HTTP.", kubai.Globe()
		if secure {
			heading, detail, icon = "HTTPS connection", "The site address uses HTTPS.", kubai.Lock()
		}
		browserSiteRow(c, p, icon, s.tr(heading), s.tr(detail), nil)
		btn := ui.ButtonBase(c.Key("site-settings")).FillWidth().Padding(6, 5).Gap(8).Radius(7).
			AlignItems(ui.Center).Label(s.tr("Site settings")).Cursor(ui.CursorPointer)
		if btn.Hovered() {
			btn.Background(p.SurfaceHover)
		}
		btn.Children(func() {
			ui.Icon(c, kubai.SlidersHorizontal()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, s.tr("Site settings")).Grow(1).FontSize(12.5).FontWeight(550)
			ui.Icon(c, kubai.ChevronRight()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
		}).OnClick(func() {
			site.details = true
			s.updateBrowserSiteData(v, "")
		})
	})
}

func (s *desktop) browserSiteSettings(c *ui.Context, p palette, v *browserView) {
	site := &v.site
	cookieNote := s.tr("Cookies and local data for this site.")
	if site.loaded {
		cookieNote = fmt.Sprintf(s.tr("Cookies in use: %d"), site.data.CookieCount)
	}
	clearButton := func(kind browser.SiteDataKind, label string) func() {
		return func() {
			btn := ui.ButtonBase(c.Key("clear-"+string(kind))).Padding(5, 9).Radius(6).Shrink(0).
				Label(s.tr(label)).Disabled(!site.loaded || site.busy).Cursor(ui.CursorPointer).
				Background(p.Surface).Border(1, p.Border)
			if btn.Hovered() && site.loaded && !site.busy {
				btn.Background(p.SurfaceHover)
			}
			btn.Children(func() { ui.Text(c, s.tr("Clear")).FontSize(11.5).SingleLine() }).OnClick(func() { site.confirm = kind })
		}
	}
	browserSiteRow(c, p, kubai.Database(), s.tr("Cookies and site data"), cookieNote, clearButton(browser.SiteStorage, "Clear cookies and site data"))
	browserSiteRow(c, p, kubai.Folder(), s.tr("Offline cache"), s.tr("Clearing the cache keeps your cookies."), clearButton(browser.SiteCache, "Clear offline cache"))
	if site.confirm != "" {
		note := s.tr("Clear this site's offline cache?")
		if site.confirm == browser.SiteStorage {
			note = s.tr("Clear this site's cookies and local data? You may be signed out.")
		}
		ui.Column(c.Key("site-clear-confirm")).FillWidth().Gap(6).Padding(8).Radius(8).Background(p.SurfaceHover).Children(func() {
			ui.Text(c, note).FillWidth().FontSize(11.5).Wrap()
			ui.Row(c).Gap(6).Justify(ui.End).Children(func() {
				ui.Button(c.Key("site-clear-cancel"), s.tr("Cancel")).OnClick(func() { site.confirm = "" })
				ui.Button(c.Key("site-clear-apply"), s.tr("Confirm clear")).OnClick(func() {
					kind := site.confirm
					site.confirm = ""
					s.updateBrowserSiteData(v, kind)
				})
			})
		})
	}
	if site.busy || site.issue != "" {
		status := site.issue
		if site.busy {
			status = s.tr("Loading site data…")
		}
		ui.Text(c, status).FillWidth().FontSize(11).TextColor(p.TextMuted).Wrap()
	}

	permissionNote := s.tr("No saved permission choices for this site.")
	if len(site.data.Permissions) > 0 {
		var choices []string
		for _, kind := range []browser.PermissionKind{browser.PermCamera, browser.PermMicrophone, browser.PermLocation, browser.PermNotifications, browser.PermClipboardRead} {
			if allowed, ok := site.data.Permissions[kind]; ok {
				state := s.tr("Permission blocked")
				if allowed {
					state = s.tr("Allowed")
				}
				choices = append(choices, s.tr("Site permission: "+string(kind))+" · "+state)
			}
		}
		if len(choices) > 0 {
			permissionNote = strings.Join(choices, "  /  ")
		}
	}
	browserSiteRow(c, p, kubai.ShieldCheck(), s.tr("Site permissions"), permissionNote, nil)
	browserSiteRow(c, p, kubai.MousePointerClick(), s.tr("Agent access"), s.tr("Agents with browser access can read and interact with this page."), nil)
}

func browserSiteRow(c *ui.Context, p palette, icon *ui.SVG, title, detail string, action func()) {
	ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Padding(3, 5).Children(func() {
		ui.Icon(c, icon).Size(14, 14).FontSize(14).TextColor(p.IconMuted).Shrink(0)
		ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
			ui.Text(c, title).FontSize(12).FontWeight(560).Wrap()
			ui.Text(c, detail).FontSize(11).TextColor(p.TextMuted).Wrap()
		})
		if action != nil {
			action()
		}
	})
}

func (s *desktop) updateBrowserSiteData(v *browserView, kind browser.SiteDataKind) {
	site := &v.site
	if site.busy {
		return
	}
	if s.ctx == nil || !s.connected {
		site.issue = s.tr("Site data is unavailable.")
		return
	}
	site.busy, site.issue = true, ""
	revision := site.revision
	args := app.BrowserSiteParams{TabID: site.tabID, Origin: site.origin, Kind: kind}
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 8*time.Second)
		defer cancel()
		var data browser.SiteData
		var err error
		if kind != "" {
			err = s.client.Call(ctx, "browser.clear_site_data", "", args, nil)
		}
		if err == nil {
			err = s.client.Call(ctx, "browser.site_data", "", args, &data)
		}
		s.postBrowser(v, func() {
			if site.revision != revision {
				return
			}
			site.busy = false
			if err != nil {
				site.issue = s.tr("Site data is unavailable.")
				return
			}
			site.loaded, site.data = true, data
		})
	}()
}
