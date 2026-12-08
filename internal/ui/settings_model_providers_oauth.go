package ui

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

func providerOAuthKey(prov domain.CustomModelProvider) string {
	slug := domain.SanitizeProviderSlug(prov.ID)
	if slug == "" {
		return "opencode-go"
	}
	return slug
}

func (s *desktop) providerOAuthStatusFor(provID string) app.ProviderOAuthStatus {
	key := domain.SanitizeProviderSlug(provID)
	if key == "" {
		key = "opencode-go"
	}
	if s.mp.oauthStatus == nil {
		return app.ProviderOAuthStatus{ProviderID: key}
	}
	if st, ok := s.mp.oauthStatus[key]; ok {
		return st
	}
	return app.ProviderOAuthStatus{ProviderID: key}
}

func (s *desktop) openProviderOAuthURL(raw string) {
	if s.mp.openURLFn != nil {
		s.mp.openURLFn(raw)
		return
	}
	openExternalURL(raw)
}

func (s *desktop) applyProviderOAuthStatuses(resp app.ProviderOAuthStatusResponse) bool {
	if s.mp.oauthStatus == nil {
		s.mp.oauthStatus = make(map[string]app.ProviderOAuthStatus)
	}
	anyRunning := false
	anyNewlySucceeded := false
	for k, st := range resp.Providers {
		key := domain.SanitizeProviderSlug(k)
		if key == "" {
			key = domain.SanitizeProviderSlug(st.ProviderID)
		}
		if key == "" {
			continue
		}
		prev := s.mp.oauthStatus[key]
		if prev.State == app.AuthRunning && st.State == app.AuthSucceeded {
			anyNewlySucceeded = true
		}
		st.ProviderID = key
		s.mp.oauthStatus[key] = st
		if st.State == app.AuthRunning {
			anyRunning = true
		}
	}
	s.bumpMP()
	s.bumpSettings()
	if anyNewlySucceeded {
		s.loadProviderQuotas(true)
	}
	return anyRunning
}

func (s *desktop) loadProviderOAuthStatus(providerID string) {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		var resp app.ProviderOAuthStatusResponse
		ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
		err := s.client.Call(ctx, "providers.oauth.status", "", app.ProviderOAuthParams{ProviderID: strings.TrimSpace(providerID)}, &resp)
		cancel()
		if err != nil {
			return
		}
		s.post(func() {
			if s.applyProviderOAuthStatuses(resp) {
				s.ensureProviderOAuthPoll()
			}
		})
	}()
}

func (s *desktop) ensureProviderOAuthPoll() {
	if s.mp.oauthPolling || !s.connected || s.ctx == nil {
		return
	}
	s.mp.oauthPolling = true
	go func() {
		defer func() {
			s.post(func() {
				s.mp.oauthPolling = false
			})
		}()
		ticker := time.NewTicker(1200 * time.Millisecond)
		defer ticker.Stop()
		failures := 0
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
				var resp app.ProviderOAuthStatusResponse
				ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
				err := s.client.Call(ctx, "providers.oauth.status", "", app.ProviderOAuthParams{}, &resp)
				cancel()
				if err != nil {
					failures++
					if failures >= 4 {
						return
					}
					continue
				}
				failures = 0
				running := false
				for _, st := range resp.Providers {
					if st.State == app.AuthRunning {
						running = true
						break
					}
				}
				s.post(func() {
					s.applyProviderOAuthStatuses(resp)
				})
				if !running {
					return
				}
			}
		}
	}()
}

func (s *desktop) startProviderOAuthLogin(provID, baseURL string) {
	key := domain.SanitizeProviderSlug(provID)
	if key == "" {
		key = "opencode-go"
	}
	if s.mp.oauthStarting == nil {
		s.mp.oauthStarting = make(map[string]bool)
	}
	if s.mp.oauthStarting[key] {
		return
	}
	if !s.connected || s.ctx == nil || s.writes == nil {
		if s.mp.oauthStatus == nil {
			s.mp.oauthStatus = make(map[string]app.ProviderOAuthStatus)
		}
		st := s.mp.oauthStatus[key]
		st.ProviderID = key
		st.State = app.AuthFailed
		st.Message = s.tr("Daemon is not connected.")
		st.Error = st.Message
		s.mp.oauthStatus[key] = st
		s.bumpMP()
		return
	}
	s.mp.oauthStarting[key] = true
	if s.mp.oauthStatus == nil {
		s.mp.oauthStatus = make(map[string]app.ProviderOAuthStatus)
	}
	st := s.mp.oauthStatus[key]
	st.ProviderID = key
	st.State = app.AuthRunning
	st.Message = s.tr("Requesting OpenCode authorization code…")
	st.Error = ""
	s.mp.oauthStatus[key] = st
	s.bumpMP()

	var res app.ProviderOAuthStatus
	s.callQuiet("providers.oauth.start", app.ProviderOAuthStartParams{
		ProviderID: key,
		BaseURL:    strings.TrimSpace(baseURL),
	}, &res, func(err error) {
		delete(s.mp.oauthStarting, key)
		if err != nil {
			cur := s.providerOAuthStatusFor(key)
			cur.State = app.AuthFailed
			cur.Message = err.Error()
			cur.Error = err.Error()
			s.mp.oauthStatus[key] = cur
			s.bumpMP()
			s.pushErrorToast(err.Error())
			return
		}
		res.ProviderID = key
		s.mp.oauthStatus[key] = res
		s.bumpMP()
		if res.AuthURL != "" {
			s.openProviderOAuthURL(res.AuthURL)
		}
		if res.State == app.AuthRunning {
			s.ensureProviderOAuthPoll()
		}
	})
}

func (s *desktop) cancelProviderOAuthLogin(provID string) {
	key := domain.SanitizeProviderSlug(provID)
	if key == "" {
		key = "opencode-go"
	}
	if !s.connected || s.ctx == nil || s.writes == nil {
		cur := s.providerOAuthStatusFor(key)
		cur.State = app.AuthCancelled
		cur.Message = s.tr("OpenCode sign-in cancelled.")
		cur.Error = ""
		if s.mp.oauthStatus == nil {
			s.mp.oauthStatus = make(map[string]app.ProviderOAuthStatus)
		}
		s.mp.oauthStatus[key] = cur
		s.bumpMP()
		return
	}
	var res app.ProviderOAuthStatus
	s.callQuiet("providers.oauth.cancel", app.ProviderOAuthParams{ProviderID: key}, &res, func(err error) {
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		res.ProviderID = key
		if s.mp.oauthStatus == nil {
			s.mp.oauthStatus = make(map[string]app.ProviderOAuthStatus)
		}
		s.mp.oauthStatus[key] = res
		s.bumpMP()
	})
}

func (s *desktop) logoutProviderOAuth(provID string) {
	key := domain.SanitizeProviderSlug(provID)
	if key == "" {
		key = "opencode-go"
	}
	if s.mp.oauthLoggingOut == nil {
		s.mp.oauthLoggingOut = make(map[string]bool)
	}
	if s.mp.oauthLoggingOut[key] {
		return
	}
	if !s.connected || s.ctx == nil || s.writes == nil {
		if s.mp.oauthStatus != nil {
			s.mp.oauthStatus[key] = app.ProviderOAuthStatus{ProviderID: key}
		}
		s.bumpMP()
		return
	}
	s.mp.oauthLoggingOut[key] = true
	s.bumpMP()
	var res app.ProviderOAuthStatus
	s.callQuiet("providers.oauth.logout", app.ProviderOAuthParams{ProviderID: key}, &res, func(err error) {
		delete(s.mp.oauthLoggingOut, key)
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpMP()
			return
		}
		res.ProviderID = key
		if s.mp.oauthStatus == nil {
			s.mp.oauthStatus = make(map[string]app.ProviderOAuthStatus)
		}
		s.mp.oauthStatus[key] = res
		s.bumpMP()
		s.loadProviderQuotas(true)
	})
}

func (s *desktop) dismissProviderOAuthBanner(provID string) {
	key := domain.SanitizeProviderSlug(provID)
	if key == "" {
		key = "opencode-go"
	}
	if s.mp.oauthStatus == nil {
		return
	}
	cur := s.mp.oauthStatus[key]
	if cur.State == app.AuthRunning {
		return
	}
	cur.State = ""
	cur.Message = ""
	cur.Error = ""
	cur.AuthURL = ""
	cur.UserCode = ""
	s.mp.oauthStatus[key] = cur
	s.bumpMP()
}

// renderProviderAuthMethodRow renders the API Key | OAuth segmented switcher for
// providers that support both authentication methods (currently OpenCode Go).
func (s *desktop) renderProviderAuthMethodRow(
	keyPrefix string,
	getAuthMode func() domain.ProviderAuthMode,
	onChange func(domain.ProviderAuthMode),
	narrow bool,
) {
	rx := s.rxInit()
	rowAttrs := []style.Attr{
		style.Width(style.Fill), style.Align(style.Center), style.Gap(12),
	}
	if narrow {
		rowAttrs = append(rowAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
	}
	ui.Row().Key(keyPrefix + "-auth-method-row").Style(rowAttrs...).Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
			ui.Text(s.trSig("Auth method")).Style(
				style.FontSize(12), style.FontWeight(580),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Text(func() string {
				_ = rx.language.Get()
				if getAuthMode() == domain.ProviderAuthOAuth {
					return s.tr("Sign in with your OpenCode account in the browser and select a Go workspace. Tokens refresh automatically.")
				}
				return s.tr("Use a personal or service account API key from OpenCode Console.")
			}).Style(
				style.FontSize(11), style.LineHeight(1.38),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
		})
		ui.Dynamic(func() {
			_ = rx.language.Get()
			settingsGlassSegmented(
				s.pal,
				keyPrefix+"-auth-mode",
				[]string{
					s.tr("API key"),
					"OAuth",
				},
				func() int {
					if getAuthMode() == domain.ProviderAuthOAuth {
						return 1
					}
					return 0
				},
				func(sel int) {
					if sel == 1 {
						onChange(domain.ProviderAuthOAuth)
					} else {
						onChange(domain.ProviderAuthAPIKey)
					}
				},
			)
		})
	})
}

// renderOpenCodeOAuthPanel renders the in-app OpenCode OAuth account status,
// browser sign-in button, live device verification code banner, and sign-out action.
func (s *desktop) renderOpenCodeOAuthPanel(
	keyPrefix string,
	getProv func() (domain.CustomModelProvider, bool),
	narrow bool,
) {
	rx := s.rxInit()

	ui.Dynamic(func() {
		_ = rx.mpRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.language.Get()
		p := s.pal()
		prov, ok := getProv()
		if !ok {
			return
		}
		key := providerOAuthKey(prov)
		st := s.providerOAuthStatusFor(key)
		starting := s.mp.oauthStarting[key]
		loggingOut := s.mp.oauthLoggingOut[key]
		running := st.State == app.AuthRunning || starting

		ui.Column().Key(keyPrefix+"-oauth-card").Style(
			style.Width(style.Fill), style.Radius(radiusControl), style.Overflow(style.Clip),
			style.BorderWidth(1),
			s.palStyle(func(cp palette) style.Attr {
				return style.Of(
					style.Background(settingsGlassTint(cp, 0.34, 0.26)),
					style.BorderColor(cp.BorderSubtle),
				)
			}),
		).Children(func() {
			// Status & Primary Action Row
			topAttrs := []style.Attr{
				style.Width(style.Fill), style.Padding(10, 12), style.Gap(10), style.Align(style.Center),
			}
			if narrow {
				topAttrs = append(topAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
			}
			ui.Row().Style(topAttrs...).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
					ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
						ui.Text(s.tr("OpenCode account")).Style(
							style.FontSize(12.5), style.FontWeight(600),
							style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
							style.SingleLine(true),
						)
						switch {
						case running:
							s.mpStatusDotPill(p, "accent", s.tr("Waiting for browser…"))
						case st.NeedsAuth:
							s.mpStatusDotPill(p, "warn", s.tr("Sign-in required"))
						case st.Connected:
							s.mpStatusDotPill(p, "ok", s.tr("Signed in"))
						default:
							s.mpStatusDotPill(p, "muted", s.tr("Not signed in"))
						}
					})

					var metaParts []string
					if strings.TrimSpace(st.Email) != "" {
						metaParts = append(metaParts, strings.TrimSpace(st.Email))
					}
					if ws := strings.TrimSpace(st.OrgName); ws != "" {
						metaParts = append(metaParts, fmt.Sprintf("%s: %s", s.tr("Workspace"), ws))
					} else if oid := strings.TrimSpace(st.OrgID); oid != "" {
						metaParts = append(metaParts, fmt.Sprintf("%s: %s", s.tr("Workspace"), oid))
					}
					if len(metaParts) > 0 {
						ui.Text(strings.Join(metaParts, " · ")).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextMuted })),
							style.SingleLine(true), style.Ellipsis("…"),
						).Selectable()
					} else if st.NeedsAuth && strings.TrimSpace(st.LastError) != "" {
						ui.Text(st.LastError).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Warning })),
						)
					} else if !st.Connected && !running {
						ui.Text(s.tr("No API key required. Sign in with OpenCode Console to authorize Go models.")).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })),
						)
					}
				})

				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true), style.Wrap(true)).Children(func() {
					if running {
						settingsGlassButton(p, keyPrefix+"-oauth-cancel", s.tr("Cancel"), kubai.X(), true, false, false, func() {
							s.cancelProviderOAuthLogin(key)
						})
					} else if st.Connected && !st.NeedsAuth {
						settingsGlassButton(p, keyPrefix+"-oauth-reconnect", s.tr("Reconnect"), kubai.RefreshCw(), true, starting, loggingOut, func() {
							s.startProviderOAuthLogin(key, prov.BaseURL)
						})
						settingsGlassButton(p, keyPrefix+"-oauth-logout", s.tr("Sign out"), kubai.UserX(), true, loggingOut, starting, func() {
							s.logoutProviderOAuth(key)
						})
					} else {
						lobeBtn(s.pal, keyPrefix+"-oauth-signin", s.trSig("Sign in with OpenCode"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.KeyRound(),
						}).OnClick(func() {
							s.startProviderOAuthLogin(key, prov.BaseURL)
						})
					}
				})
			})

			// Live Device Authorization / Feedback Banner
			if st.State != "" && st.State != app.AuthIdle {
				s.renderOpenCodeOAuthBanner(p, keyPrefix, key, prov.BaseURL, st)
			}
		})
	})
}

func (s *desktop) renderOpenCodeOAuthBanner(p palette, keyPrefix, key, baseURL string, st app.ProviderOAuthStatus) {
	running := st.State == app.AuthRunning
	var bg, border, ink style.Color
	switch st.State {
	case app.AuthSucceeded:
		bg, border, ink = p.SuccessSurface, p.Success.Alpha(0.30), p.Success
	case app.AuthFailed:
		bg, border, ink = p.DangerSurface, p.Danger.Alpha(0.32), p.Danger
	case app.AuthCancelled:
		bg, border, ink = p.WarningSurface, p.Warning.Alpha(0.30), p.Warning
	default:
		bg, border, ink = p.AccentSurface.Alpha(0.55), p.Accent.Alpha(0.32), p.Accent
	}

	ui.Column().Key(keyPrefix+"-oauth-banner").Style(
		style.Width(style.Fill), style.Padding(10, 12), style.Gap(8),
		style.BorderWidth(1, 0, 0, 0),
		style.Background(bg), style.BorderColor(border),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
			if running {
				paintSpinningIcon(keyPrefix+"-oauth-spin", kubai.LoaderCircle(), 13, 13, func() style.Color { return ink }, time.Second, s.reduceMotion)
			} else {
				icon := kubai.Info()
				switch st.State {
				case app.AuthSucceeded:
					icon = kubai.CheckCircle2()
				case app.AuthFailed:
					icon = kubai.CircleAlert()
				}
				ui.Icon(icon).Style(style.FontSize(13.5), style.TextColor(ink), style.NoShrink(true))
			}

			msg := strings.TrimSpace(st.Message)
			if msg == "" {
				if running {
					msg = s.tr("Open the OpenCode Console link, confirm the code, and select a workspace with Go.")
				} else {
					msg = string(st.State)
				}
			} else {
				msg = s.tr(msg)
			}
			ui.Text(msg).Style(
				style.FontSize(12), style.FontWeight(540), style.Grow(1), style.MinWidth(0),
				style.TextColor(p.Text),
			)

			if running && strings.TrimSpace(st.AuthURL) != "" {
				authURL := strings.TrimSpace(st.AuthURL)
				settingsGlassButton(p, keyPrefix+"-oauth-open-url", s.tr("Open login page"), kubai.ExternalLink(), true, false, false, func() {
					s.openProviderOAuthURL(authURL)
				})
				action.CopyButton(authURL, action.CopyButtonProps{Size: ltheme.Small}).Key(keyPrefix + "-oauth-copy-url")
			}
			if st.State == app.AuthFailed {
				settingsGlassButton(p, keyPrefix+"-oauth-retry", s.tr("Retry"), kubai.RefreshCw(), true, false, false, func() {
					s.startProviderOAuthLogin(key, baseURL)
				})
			}
			if !running {
				ui.ButtonBase().Key(keyPrefix+"-oauth-dismiss").Label(s.tr("Close")).Style(
					style.Width(22), style.Height(22), style.Radius(6), style.Align(style.Center),
					style.Justify(style.Center), style.Cursor(style.CursorPointer),
					style.TextColor(p.TextMuted), style.Hover(style.Background(p.SurfaceHover)),
				).Children(func() {
					ui.Icon(kubai.X()).Style(style.FontSize(11.5))
				}).OnClick(func() {
					s.dismissProviderOAuthBanner(key)
				})
			}
		})

		if running && strings.TrimSpace(st.UserCode) != "" {
			code := strings.TrimSpace(st.UserCode)
			ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
				ui.Text(s.tr("Verification code:")).Style(
					style.FontSize(11.5), style.TextColor(p.TextMuted), style.SingleLine(true),
				)
				ui.Row().Style(
					style.Height(24), style.Padding(0, 9), style.Radius(6), style.Align(style.Center), style.BorderWidth(1),
					style.Background(p.Surface), style.BorderColor(p.Border), style.TextColor(p.Text), style.Font(p.CodeFont),
				).Children(func() {
					ui.Text(code).Style(style.FontSize(12.5), style.FontWeight(700), style.SingleLine(true)).Selectable()
				})
				action.CopyButton(code, action.CopyButtonProps{Size: ltheme.Small}).Key(keyPrefix + "-oauth-copy-code")
			})
		}
	})
}
