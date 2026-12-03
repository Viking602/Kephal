package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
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

func (s *desktop) renderNativeOAuthActionButtons(c *ui.Context, p palette, keyPrefix, rt string, loggedIn, available bool) {
	if !app.RuntimeSupportsNativeOAuth(rt) {
		return
	}
	job := s.authJobs[rt]
	running := job.State == app.AuthRunning

	ui.Row(c.Key(keyPrefix+"-actions")).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
		if running {
			lbl := s.tr("Signing in…")
			if job.Action == "logout" {
				lbl = s.tr("Signing out…")
			}
			ui.Row(c).Height(28).Padding(0, 10).Gap(5).Radius(8).AlignItems(ui.Center).
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
				spin := ui.Icon(c, kubai.LoaderCircle()).FontSize(12).TextColor(p.Accent).Shrink(0)
				if !s.reduceMotion(c) {
					spin.Rotate(spin.Loop("oauth-spin-"+rt, time.Second, ui.Linear) * 360)
				}
				ui.Text(c, lbl).FontSize(12).FontWeight(580).TextColor(p.Accent).SingleLine()
			})
			settingsGlassButton(c, p, keyPrefix+"-cancel", s.tr("Cancel"), kubai.X(), true, false, false, func() {
				s.cancelRuntimeAuth(rt)
			})
			return
		}

		if !available {
			settingsGlassButton(c, p, keyPrefix+"-install", s.tr("Install CLI"), kubai.Download(), true, false, false, func() {
				s.openSettings(1, rt)
			})
			return
		}

		if !loggedIn {
			lobeBtn(c, p, keyPrefix+"-login", s.tr("OAuth Sign In"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.KeyRound(),
			}).OnClick(func() {
				s.startRuntimeAuthLogin(rt)
			})
			return
		}

		settingsGlassButton(c, p, keyPrefix+"-relogin", s.tr("Switch account"), kubai.RefreshCw(), true, false, false, func() {
			s.startRuntimeAuthLogin(rt)
		})
		if app.RuntimeSupportsNativeLogout(rt) {
			settingsGlassButton(c, p, keyPrefix+"-logout", s.tr("Sign out"), kubai.UserX(), true, false, false, func() {
				s.startRuntimeAuthLogout(rt)
			})
		}
	})
}

func authOutputNeedsManualInput(output string) bool {
	low := strings.ToLower(output)
	return strings.Contains(low, "paste") ||
		strings.Contains(low, "enter code") ||
		strings.Contains(low, "authorization code") ||
		strings.Contains(low, "redirect url")
}

func (s *desktop) renderNativeOAuthJobBanner(c *ui.Context, p palette, keyPrefix, rt string) {
	if s.authJobs == nil {
		return
	}
	job, ok := s.authJobs[rt]
	if !ok || job.State == "" || job.State == app.AuthIdle {
		return
	}

	bg, bd, fg := p.AccentSurface.Alpha(0.55), p.Accent.Alpha(0.32), p.Accent
	switch job.State {
	case app.AuthSucceeded:
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.30), p.Success
	case app.AuthFailed:
		bg, bd, fg = p.DangerSurface, p.Danger.Alpha(0.32), p.Danger
	case app.AuthCancelled:
		bg, bd, fg = p.WarningSurface, p.Warning.Alpha(0.30), p.Warning
	}

	ui.Column(c.Key(keyPrefix+"-job")).FillWidth().Padding(10, 14).Gap(8).
		Background(bg).BorderWidth(1, 0, 0, 0).BorderColor(bd).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
			switch job.State {
			case app.AuthRunning:
				spin := ui.Icon(c, kubai.LoaderCircle()).FontSize(13).TextColor(fg).Shrink(0)
				if !s.reduceMotion(c) {
					spin.Rotate(spin.Loop("oauth-banner-spin-"+rt, time.Second, ui.Linear) * 360)
				}
			case app.AuthSucceeded:
				ui.Icon(c, kubai.CheckCircle2()).FontSize(13.5).TextColor(fg).Shrink(0)
			case app.AuthFailed:
				ui.Icon(c, kubai.CircleAlert()).FontSize(13.5).TextColor(fg).Shrink(0)
			default:
				ui.Icon(c, kubai.Info()).FontSize(13.5).TextColor(fg).Shrink(0)
			}

			msg := strings.TrimSpace(job.Message)
			if msg == "" {
				if job.State == app.AuthRunning {
					msg = fmt.Sprintf(s.tr("Waiting for %s OAuth login in browser…"), runtimeName(rt))
				} else {
					msg = string(job.State)
				}
			}
			ui.Text(c, msg).FontSize(12).FontWeight(540).TextColor(p.Text).Grow(1).MinWidth(0)

			if job.State == app.AuthRunning && job.AuthURL != "" {
				u := job.AuthURL
				settingsGlassButton(c, p, keyPrefix+"-open-url", s.tr("Open login page"), kubai.ExternalLink(), true, false, false, func() {
					openExternalURL(u)
				})
				action.CopyButton(c.Key(keyPrefix+"-copy-url"), u, action.CopyButtonProps{Size: ltheme.Small})
			}

			if job.State == app.AuthFailed {
				settingsGlassButton(c, p, keyPrefix+"-retry", s.tr("Retry"), kubai.RefreshCw(), true, false, false, func() {
					s.startRuntimeAuthLogin(rt)
				})
			}
			if job.State != app.AuthRunning {
				closeBtn := ui.ButtonBase(c.Key(keyPrefix+"-dismiss")).Label(s.tr("Close")).
					Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
				if closeBtn.Hovered() {
					closeBtn.Background(p.SurfaceHover)
				}
				closeBtn.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextMuted)
				}).OnClick(func() {
					s.dismissRuntimeAuthJob(rt)
				})
			}
		})

		if job.State == app.AuthRunning && job.UserCode != "" {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
				ui.Text(c, s.tr("Verification code:")).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
				ui.Row(c).Height(24).Padding(0, 9).Radius(6).AlignItems(ui.Center).
					Background(p.Surface).Border(1, p.Border).Children(func() {
					ui.Text(c, job.UserCode).Font(p.CodeFont).FontSize(12.5).FontWeight(700).TextColor(p.Text).SingleLine().Selectable()
				})
				action.CopyButton(c.Key(keyPrefix+"-copy-code"), job.UserCode, action.CopyButtonProps{Size: ltheme.Small})
			})
		}

		if job.State == app.AuthRunning && authOutputNeedsManualInput(job.Output) {
			s.ensureSettingsInit()
			val := s.authInputText[rt]
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				box := ui.Row(c).Grow(1).MinWidth(0).Height(28).Padding(0, 8).Radius(7).AlignItems(ui.Center).
					Background(p.Surface).Border(1, p.Border)
				box.Children(func() {
					in := glassTextInput(c.Key(keyPrefix+"-input"), p, &val).
						Placeholder(s.tr("Paste callback code or URL and press Enter…")).
						PlaceholderColor(p.TextSubtle).Label(s.tr("OAuth callback code")).
						Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false)
					in.OnSubmit(func() {
						s.sendRuntimeAuthInput(rt, val)
					})
				})
				s.authInputText[rt] = val
				settingsGlassButton(c, p, keyPrefix+"-submit-input", s.tr("Submit"), kubai.ArrowRight(), true, false, strings.TrimSpace(val) == "", func() {
					s.sendRuntimeAuthInput(rt, val)
				})
			})
		}
	})
}
