package ui

import (
	"context"
	"fmt"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/browser/policy"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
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

type siteOriginKey struct {
	tabID  uint64
	origin string
}

func (s *desktop) browserSiteBadge(t domain.Thread, v *browserView) {
	const badgeSize = 23
	rx := v.rxInit()

	readOrigin := func() siteOriginKey {
		_ = s.browserStateRev(t.ID, v)
		tab, hasTab := s.activeBrowserTab(v)
		if !hasTab {
			return siteOriginKey{}
		}
		origin, _ := policy.DestinationOrigin(tab.Snapshot.URL)
		return siteOriginKey{tabID: tab.Snapshot.TabID, origin: origin}
	}

	ui.Watch(readOrigin, func(k, _ siteOriginKey) {
		site := &v.site
		if site.tabID != k.tabID || site.origin != k.origin {
			wasOpen := site.open
			*site = browserSiteView{tabID: k.tabID, origin: k.origin, revision: site.revision + 1}
			if rx.siteOpen.Peek() {
				rx.siteOpen.Set(false)
			}
			v.bumpSite()
			if wasOpen {
				s.bumpBrowserView(t.ID, v)
			}
		}
	})

	siteOpenInit := false
	ui.Watch(rx.siteOpen.Get, func(open, _ bool) {
		if !siteOpenInit {
			siteOpenInit = true
			v.site.open = open
			return
		}
		v.site.open = open
		if !open {
			v.site.details = false
			v.site.confirm = ""
		}
		v.bumpSite()
		s.bumpBrowserView(t.ID, v)
	})

	ui.DynamicOn(readOrigin, func(k siteOriginKey) {
		if k.origin == "" {
			ui.Box().Key("bnav-site-badge").Style(
				style.Width(badgeSize),
				style.Height(badgeSize),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
			).Children(func() {
				ui.Icon(kubai.Search()).Style(
					style.FontSize(13),
					style.TextColor(func() style.Color {
						_ = s.browserStateRev(t.ID, v)
						tab, hasTab := s.activeBrowserTab(v)
						isPriv := hasTab && tab.Snapshot.Context.Kind == "private"
						return resolveBrowserChromePalette(s.pal(), isPriv).navIcon
					}),
				)
			})
			return
		}

		secure := strings.HasPrefix(k.origin, "https://")
		icon := kubai.SlidersHorizontal()
		if !secure {
			icon = kubai.TriangleAlert()
		}
		anchor := ui.ButtonBase().Key("bnav-site-badge").
			Label(s.trSig("Site information")).
			Expanded(rx.siteOpen.Get).
			Style(
				style.Width(badgeSize),
				style.Height(badgeSize),
				style.Radius(5),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
				browserChromeButtonStyle(s.pal, rx.siteOpen.Get, nil, s.reduceMotion),
			)
		anchor.Children(func() {
			ui.Icon(icon).Style(style.FontSize(14))
		}).OnClick(func() {
			site := &v.site
			if site.tabID != k.tabID || site.origin != k.origin {
				*site = browserSiteView{tabID: k.tabID, origin: k.origin, revision: site.revision + 1}
			}
			next := !rx.siteOpen.Peek()
			site.details, site.confirm = false, ""
			if next {
				v.setMenuOpen(false)
			}
			v.setSiteOpen(next)
			s.bumpBrowserView(t.ID, v)
		})

		ui.PopoverBase(anchor, rx.siteOpen, func(panel ui.Element) {
			panel.Key("browser-site-popover")
			s.styleBrowserPopover(panel, 306, 10)
			s.browserSitePopover(v, k.origin, secure)
		}, ui.Placement{Side: ui.SideBottom, Align: style.Start, Offset: 5})
	})
}

func (s *desktop) browserSitePopover(v *browserView, origin string, secure bool) {
	site := &v.site
	rx := v.rxInit()
	_, host, _ := strings.Cut(origin, "://")
	isDetails := func() bool {
		_ = rx.siteRev.Get()
		return site.details
	}

	ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center)).Children(func() {
			ui.Show(isDetails, func() {
				s.browserIconButton("site-back", s.trSig("Back"), kubai.ArrowLeft(), nil, nil, func() {
					site.details, site.confirm = false, ""
					v.bumpSite()
				})
				ui.Text(s.trSig("Site settings")).Style(style.FontSize(13), style.FontWeight(600), style.NoShrink(true))
			}, func() {
				ui.Icon(kubai.Globe()).Style(
					style.FontSize(14),
					style.TextColor(func() style.Color { return s.pal().IconMuted }),
					style.NoShrink(true),
				)
			})
			ui.Text(host).Style(style.Grow(1), style.MinWidth(0), style.SingleLine(true), style.Ellipsis("…"), style.FontSize(12.5), style.FontWeight(550))
		})
		ui.Box().Style(
			style.Height(1),
			style.Width(style.Fill),
			style.Background(func() style.Color { return s.pal().BorderSubtle }),
		)
		ui.Show(isDetails, func() {
			s.browserSiteSettings(v)
		}, func() {
			heading, detail, icon := "Connection is not encrypted", "This site uses HTTP.", kubai.Globe()
			if secure {
				heading, detail, icon = "HTTPS connection", "The site address uses HTTPS.", kubai.Lock()
			}
			browserSiteRow(s.pal, icon, s.trSig(heading), s.trSig(detail), nil)
			btn := ui.ButtonBase().Key("site-settings").Label(s.trSig("Site settings")).Style(
				style.Width(style.Fill),
				style.Padding(6, 5),
				style.Gap(8),
				style.Radius(7),
				style.Align(style.Center),
				style.Cursor(style.CursorPointer),
			)
			styleGlassOptionRow(btn, s.pal, nil)
			btn.Children(func() {
				ui.Icon(kubai.SlidersHorizontal()).Style(
					style.FontSize(14),
					style.TextColor(func() style.Color { return s.pal().IconMuted }),
					style.NoShrink(true),
				)
				ui.Text(s.trSig("Site settings")).Style(style.Grow(1), style.FontSize(12.5), style.FontWeight(550))
				ui.Icon(kubai.ChevronRight()).Style(
					style.FontSize(12),
					style.TextColor(func() style.Color { return s.pal().IconMuted }),
					style.NoShrink(true),
				)
			}).OnClick(func() {
				site.details = true
				v.bumpSite()
				s.updateBrowserSiteData(v, "")
			})
		})
	})
}

func (s *desktop) browserSiteSettings(v *browserView) {
	site := &v.site
	rx := v.rxInit()

	cookieNote := func() string {
		_ = rx.siteRev.Get()
		_ = s.rxInit().language.Get()
		if site.loaded {
			return fmt.Sprintf(s.tr("Cookies in use: %d"), site.data.CookieCount)
		}
		return s.tr("Cookies and local data for this site.")
	}
	clearDisabled := func() bool {
		_ = rx.siteRev.Get()
		return !site.loaded || site.busy
	}
	clearButton := func(kind browser.SiteDataKind, label string) func() {
		return func() {
			nebulaSecondaryButton(s.pal, "clear-"+string(kind), s.trSig("Clear"), nil, 26, clearDisabled, func() {
				site.confirm = kind
				v.bumpSite()
			}).Label(s.trSig(label))
		}
	}

	browserSiteRow(s.pal, kubai.Database(), s.trSig("Cookies and site data"), cookieNote, clearButton(browser.SiteStorage, "Clear cookies and site data"))
	browserSiteRow(s.pal, kubai.Folder(), s.trSig("Offline cache"), s.trSig("Clearing the cache keeps your cookies."), clearButton(browser.SiteCache, "Clear offline cache"))

	ui.Show(func() bool {
		_ = rx.siteRev.Get()
		return site.confirm != ""
	}, func() {
		note := func() string {
			_ = rx.siteRev.Get()
			_ = s.rxInit().language.Get()
			if site.confirm == browser.SiteStorage {
				return s.tr("Clear this site's cookies and local data? You may be signed out.")
			}
			return s.tr("Clear this site's offline cache?")
		}
		ui.Column().Key("site-clear-confirm").Style(
			style.Width(style.Fill),
			style.Gap(6),
			style.Padding(8),
			style.Radius(8),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.Background(settingsGlassControlBg(p, false)),
					style.BorderColor(p.BorderSubtle),
				)
			}),
		).Children(func() {
			ui.Text(note).Style(style.Width(style.Fill), style.FontSize(11.5))
			ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Justify(style.End)).Children(func() {
				nebulaSecondaryButton(s.pal, "site-clear-cancel", s.trSig("Cancel"), nil, 26, false, func() {
					site.confirm = ""
					v.bumpSite()
				})
				nebulaDangerButton(s.pal, "site-clear-apply", s.trSig("Confirm clear"), nil, 26, false, false, func() {
					kind := site.confirm
					site.confirm = ""
					v.bumpSite()
					s.updateBrowserSiteData(v, kind)
				})
			})
		})
	})

	ui.Show(func() bool {
		_ = rx.siteRev.Get()
		return site.busy || site.issue != ""
	}, func() {
		status := func() string {
			_ = rx.siteRev.Get()
			_ = s.rxInit().language.Get()
			if site.busy {
				return s.tr("Loading site data…")
			}
			return site.issue
		}
		ui.Text(status).Style(
			style.Width(style.Fill),
			style.FontSize(11),
			style.TextColor(func() style.Color { return s.pal().TextMuted }),
		)
	})

	permissionNote := func() string {
		_ = rx.siteRev.Get()
		_ = s.rxInit().language.Get()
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
				return strings.Join(choices, "  /  ")
			}
		}
		return s.tr("No saved permission choices for this site.")
	}
	browserSiteRow(s.pal, kubai.ShieldCheck(), s.trSig("Site permissions"), permissionNote, func() {
		ui.Show(func() bool {
			_ = rx.siteRev.Get()
			return v.engine.CEF && len(site.data.Permissions) > 0
		}, func() {
			nebulaSecondaryButton(s.pal, "reset-site-permissions", s.trSig("Reset permissions"), nil, 26, func() bool {
				_ = rx.siteRev.Get()
				return site.busy
			}, func() { s.updateBrowserSiteData(v, browser.SitePermissions) })
		})
	})
	browserSiteRow(s.pal, kubai.MousePointerClick(), s.trSig("Agent access"), s.trSig("Agents with browser access can read and interact with this page."), nil)
}

func browserSiteRow[S1 ui.StringValue, S2 ui.StringValue](pal func() palette, icon *ui.SVG, title S1, detail S2, action func()) {
	ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Padding(3, 5)).Children(func() {
		ui.Icon(icon).Style(
			style.Width(14),
			style.Height(14),
			style.FontSize(14),
			style.TextColor(func() style.Color { return pal().IconMuted }),
			style.NoShrink(true),
		)
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
			ui.Text(title).Style(style.FontSize(12), style.FontWeight(560))
			ui.Text(detail).Style(
				style.FontSize(11),
				style.TextColor(func() style.Color { return pal().TextMuted }),
			)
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
		v.bumpSite()
		return
	}
	site.busy, site.issue = true, ""
	v.bumpSite()
	revision := site.revision
	args := app.BrowserSiteParams{TabID: site.tabID, Origin: site.origin, Kind: kind}
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 8*time.Second)
		defer cancel()
		var data browser.SiteData
		var err error
		if kind == browser.SitePermissions {
			err = s.client.Call(ctx, "browser.reset_site_permissions", "", args, nil)
		} else if kind != "" {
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
				v.bumpSite()
				return
			}
			site.loaded, site.data = true, data
			v.bumpSite()
		})
	}()
}
