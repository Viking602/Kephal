package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

// formatAccountPrimaryLabel returns the clearest non-secret identifier for a
// signed-in account (email first, then display name / workspace, then auth label).
func (s *desktop) formatAccountPrimaryLabel(rt string, acc *agent.AccountInfo) string {
	if acc == nil || !acc.LoggedIn {
		return s.tr("Not signed in")
	}
	if e := strings.TrimSpace(acc.Email); e != "" {
		return e
	}
	if w := strings.TrimSpace(acc.Workspace); w != "" {
		return w
	}
	if m := s.authMethodDisplay(rt, acc.AuthMethod); m != "" {
		return m
	}
	return s.tr("Signed in")
}

// formatLoginAccountSidebarSub returns a concise sidebar subtitle showing the
// logged-in account (email/plan) cleanly on connected subscription rows.
func (s *desktop) formatLoginAccountSidebarSub(rt string, acc *agent.AccountInfo, modelCount int) string {
	if acc != nil && acc.LoggedIn {
		if email := strings.TrimSpace(acc.Email); email != "" {
			return email
		}
		if ws := strings.TrimSpace(acc.Workspace); ws != "" {
			return ws
		}
		if plan := strings.TrimSpace(acc.Plan); plan != "" {
			return fmt.Sprintf("%s · %s", plan, fmt.Sprintf(s.tr("%d models"), modelCount))
		}
	}
	if rt == "codex" {
		authLbl := "OAuth"
		if acc != nil && strings.EqualFold(strings.TrimSpace(acc.AuthMethod), "api_key") {
			authLbl = "API Key"
		}
		return fmt.Sprintf("%s · %s", authLbl, fmt.Sprintf(s.tr("%d models"), modelCount))
	}
	return fmt.Sprintf("%s · %s", s.loginProviderAuthBadge(rt), fmt.Sprintf(s.tr("%d models"), modelCount))
}

func (s *desktop) nativeOAuthSignInHint(rt string) string {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "codex":
		synced := strings.Join(s.codexSyncedRuntimeNames(), " / ")
		if synced != "" {
			return fmt.Sprintf(s.tr("Sign in with Codex native OAuth to share models across Codex and %s (any OpenAI Responses agent)."), synced)
		}
		return s.tr("Sign in with Codex native OAuth to load OpenAI (Codex) models.")
	case "claude":
		return s.tr("Sign in with Claude Code native OAuth. OAuth models apply only within Claude Code.")
	case "agy":
		return s.tr("Sign in with AGY native Google OAuth. Google login models apply only within AGY.")
	case "dim":
		return s.tr("Sign in with DimAgent native OAuth. Dim OAuth models apply only within DimAgent.")
	default:
		return s.tr("Sign in with the official CLI to view account details and live quota.")
	}
}

func (s *desktop) renderNativeOAuthActionButtons(_ palette, keyPrefix, rt string, loggedIn, available bool) {
	if !app.RuntimeSupportsNativeOAuth(rt) {
		return
	}
	rx := s.rxInit()
	job := func() app.AuthJob {
		_ = rx.settingsRev.Get()
		return s.authJobs[rt]
	}
	accent := s.palColor(func(p palette) style.Color { return p.Accent })
	ui.Row().Key(keyPrefix+"-actions").Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.Show(func() bool { return job().State == app.AuthRunning }, func() {
			ui.Row().Style(
				style.Height(28), style.Padding(0, 10), style.Gap(5), style.Radius(8), style.Align(style.Center), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.32)))
				}),
			).Children(func() {
				paintSpinningIcon("oauth-spin-"+rt, kubai.LoaderCircle(), 12, 12, accent, time.Second, s.reduceMotion)
				ui.Text(func() string {
					if job().Action == "logout" {
						return s.trSig("Signing out…")()
					}
					return s.trSig("Signing in…")()
				}).Style(style.FontSize(12), style.FontWeight(580), style.TextColor(accent), style.SingleLine(true))
			})
			settingsGlassButton(s.pal, keyPrefix+"-cancel", s.trSig("Cancel"), kubai.X(), true, false, false, func() {
				s.cancelRuntimeAuth(rt)
			})
		}, func() {
			type accountState struct{ loggedIn, available bool }
			ui.DynamicOn(func() accountState {
				_ = rx.probesRev.Get()
				_ = rx.settingsRev.Get()
				state := accountState{loggedIn, available}
				if info, ok := s.probes[rt]; ok {
					state = accountState{s.isLoginAccountConnected(rt), info.Available}
				}
				return state
			}, func(state accountState) {
				switch {
				case !state.available:
					settingsGlassButton(s.pal, keyPrefix+"-install", s.trSig("Install CLI"), kubai.Download(), true, false, false, func() {
						s.openSettings(1, rt)
					})
				case !state.loggedIn:
					lobeBtn(s.pal, keyPrefix+"-login", s.trSig("OAuth Sign In"), btnOpts{
						Variant: action.Primary, Size: ltheme.Small, Icon: kubai.KeyRound(),
					}).OnClick(func() { s.startRuntimeAuthLogin(rt) })
				default:
					settingsGlassButton(s.pal, keyPrefix+"-relogin", s.trSig("Switch account"), kubai.RefreshCw(), true, false, false, func() {
						s.startRuntimeAuthLogin(rt)
					})
					if app.RuntimeSupportsNativeLogout(rt) {
						settingsGlassButton(s.pal, keyPrefix+"-logout", s.trSig("Sign out"), kubai.UserX(), true, false, false, func() {
							s.startRuntimeAuthLogout(rt)
						})
					}
				}
			})
		})
	})
}

func authOutputNeedsManualInput(output string) bool {
	low := strings.ToLower(output)
	return strings.Contains(low, "paste") ||
		strings.Contains(low, "enter code") ||
		strings.Contains(low, "authorization code") ||
		strings.Contains(low, "redirect url")
}

func (s *desktop) renderNativeOAuthJobBanner(_ palette, keyPrefix, rt string) {
	rx := s.rxInit()
	job := func() app.AuthJob {
		_ = rx.settingsRev.Get()
		return s.authJobs[rt]
	}
	running := func() bool { return job().State == app.AuthRunning }
	colors := func(p palette) (bg, border, ink style.Color) {
		switch job().State {
		case app.AuthSucceeded:
			return p.SuccessSurface, p.Success.Alpha(0.30), p.Success
		case app.AuthFailed:
			return p.DangerSurface, p.Danger.Alpha(0.32), p.Danger
		case app.AuthCancelled:
			return p.WarningSurface, p.Warning.Alpha(0.30), p.Warning
		default:
			return p.AccentSurface.Alpha(0.55), p.Accent.Alpha(0.32), p.Accent
		}
	}
	ink := s.palColor(func(p palette) style.Color {
		_, _, fg := colors(p)
		return fg
	})
	ui.Show(func() bool {
		state := job().State
		return state != "" && state != app.AuthIdle
	}, func() {
		ui.Column().Key(keyPrefix+"-job").Style(
			style.Width(style.Fill), style.Padding(10, 14), style.Gap(8), style.BorderWidth(1, 0, 0, 0),
			s.palStyle(func(p palette) style.Attr {
				bg, border, _ := colors(p)
				return style.Of(style.Background(bg), style.BorderColor(border))
			}),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
				ui.Show(running, func() {
					paintSpinningIcon("oauth-banner-spin-"+rt, kubai.LoaderCircle(), 13, 13, ink, time.Second, s.reduceMotion)
				}, func() {
					ui.Icon(func() *ui.SVG {
						switch job().State {
						case app.AuthSucceeded:
							return kubai.CheckCircle2()
						case app.AuthFailed:
							return kubai.CircleAlert()
						default:
							return kubai.Info()
						}
					}).Style(style.FontSize(13.5), style.TextColor(ink), style.NoShrink(true))
				})

				ui.Text(func() string {
					current := job()
					if msg := strings.TrimSpace(current.Message); msg != "" {
						return msg
					}
					if current.State == app.AuthRunning {
						return fmt.Sprintf(s.trSig("Waiting for %s OAuth login in browser…")(), runtimeName(rt))
					}
					return string(current.State)
				}).Style(
					style.FontSize(12), style.FontWeight(540), style.Grow(1), style.MinWidth(0),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
				ui.Show(func() bool { return running() && job().AuthURL != "" }, func() {
					settingsGlassButton(s.pal, keyPrefix+"-open-url", s.trSig("Open login page"), kubai.ExternalLink(), true, false, false, func() {
						openExternalURL(ui.Untrack(job).AuthURL)
					})
					ui.DynamicOn(func() string { return job().AuthURL }, func(url string) {
						action.CopyButton(url, action.CopyButtonProps{Size: ltheme.Small}).Key(keyPrefix + "-copy-url")
					})
				})
				ui.Show(func() bool { return job().State == app.AuthFailed }, func() {
					settingsGlassButton(s.pal, keyPrefix+"-retry", s.trSig("Retry"), kubai.RefreshCw(), true, false, false, func() {
						s.startRuntimeAuthLogin(rt)
					})
				})
				ui.Show(func() bool { return !running() }, func() {
					ui.ButtonBase().Key(keyPrefix+"-dismiss").Label(s.trSig("Close")).Style(
						style.Width(22), style.Height(22), style.Radius(6), style.Align(style.Center),
						style.Justify(style.Center), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.TextColor(p.TextMuted), style.Hover(style.Background(p.SurfaceHover)))
						}),
					).Children(func() {
						ui.Icon(kubai.X()).Style(style.FontSize(11.5))
					}).OnClick(func() { s.dismissRuntimeAuthJob(rt) })
				})
			})

			ui.Show(func() bool { return running() && job().UserCode != "" }, func() {
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
					ui.Text(s.trSig("Verification code:")).Style(
						style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true),
					)
					ui.Row().Style(
						style.Height(24), style.Padding(0, 9), style.Radius(6), style.Align(style.Center), style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Background(p.Surface), style.BorderColor(p.Border), style.TextColor(p.Text), style.Font(p.CodeFont))
						}),
					).Children(func() {
						ui.Text(func() string { return job().UserCode }).
							Style(style.FontSize(12.5), style.FontWeight(700), style.SingleLine(true)).Selectable()
					})
					ui.DynamicOn(func() string { return job().UserCode }, func(code string) {
						action.CopyButton(code, action.CopyButtonProps{Size: ltheme.Small}).Key(keyPrefix + "-copy-code")
					})
				})
			})

			ui.Show(func() bool {
				current := job()
				return current.State == app.AuthRunning && authOutputNeedsManualInput(current.Output)
			}, func() {
				draft := ui.NewSignal(s.authInputText[rt])
				submit := func() {
					if text := strings.TrimSpace(draft.Peek()); text != "" {
						s.sendRuntimeAuthInput(rt, text)
						draft.Set("")
					}
				}
				ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
					ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
						in := s.glassPasswordField(keyPrefix+"-input", draft, field.InputProps{Size: ltheme.Small})
						in.Placeholder(s.trSig("Paste callback code or URL and press Enter…")).OnSubmit(submit).OnChange(func() {
							s.ensureSettingsInit()
							s.authInputText[rt] = draft.Peek()
						}).Label(s.trSig("OAuth callback code"))
					})
					settingsGlassButton(s.pal, keyPrefix+"-submit-input", s.trSig("Submit"), kubai.ArrowRight(), true, false,
						func() bool { return strings.TrimSpace(draft.Get()) == "" }, submit)
				})
			})
		})
	})
}
