package ui

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
)

func TestCodexQuotaResetButtonAndRecoveryAnimation(t *testing.T) {
	for _, mode := range []struct {
		name          string
		dark, reduced bool
	}{{"light", false, false}, {"dark", true, false}, {"reduced-motion", false, true}} {
		t.Run(mode.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.ReduceMotion = mode.reduced
			s.prefs.Appearance = "light"
			if mode.dark {
				s.prefs.Appearance = "dark"
			}
			s.prefs.Wallpaper = wallpaperPresetRef("alpine-dusk")
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			s.ctx, s.connected = ctx, true
			dir := t.TempDir()
			listener, err := ipc.Listen(dir)
			if err != nil {
				t.Fatal(err)
			}
			s.client = ipc.Client{DataDir: dir}
			calls := make(chan agent.QuotaResetParams, 2)
			go func() {
				_ = ipc.Serve(ctx, listener, func(ctx context.Context, req ipc.Request) (any, error) {
					var params agent.QuotaResetParams
					if req.Method != "codex.quota.reset" || json.Unmarshal(req.Params, &params) != nil {
						return nil, fmt.Errorf("unexpected IPC request %s", req.Method)
					}
					select {
					case calls <- params:
					case <-ctx.Done():
					}
					return nil, errors.New("fixture interrupted before sending the response")
				})
			}()
			account := &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "account@example.test", Plan: "Pro"}
			now := time.Now()
			late := agent.QuotaResetCredit{ID: "later-card", Title: "周末重置卡", Status: "available", ExpiresAt: now.Add(72 * time.Hour).Unix(), GrantedAt: now.Add(-24 * time.Hour).Unix()}
			early := agent.QuotaResetCredit{ID: "earlier-card", Title: "优先到期卡", Status: "available", ExpiresAt: now.Add(12 * time.Hour).Unix()}
			past := agent.QuotaResetCredit{ID: "past-card", Title: "旧重置卡", Status: "available", ExpiresAt: now.Add(-time.Hour).Unix()}
			before := agent.QuotaBucket{ID: "codex:secondary", Label: "Weekly limit", WindowMinutes: 7 * 24 * 60,
				UsedPercent: 74, ResetsAt: time.Now().Add(48 * time.Hour).Unix()}
			s.probes = map[string]agent.Info{"codex": {Account: account, Quota: &agent.QuotaInfo{
				ResetCredits: 3, ResetCreditsKnown: true, ResetCards: []agent.QuotaResetCredit{late, past, early},
				Credits: "47,960", Buckets: []agent.QuotaBucket{before},
			}}}
			p := resolvePalette("spring-missive", mode.dark, ui.Preferences{})
			p.Wallpaper = presetWallpaperBitmap("alpine-dusk", true)
			tt, viewContext := newUITesterWithContext(func() {
				c := ui.Current()
				c.SetTheme(themeConfigFor("spring-missive").Theme(mode.dark))
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(20)).Draw(func(pt *ui.Painter, r ui.Rect) {
					drawThemeBackdropRounded(pt, r, p, 0)
				}).Children(func() {
					s.settingsProviderAccountQuotaCard(p, "codex", s.probes["codex"], false)
				})
				s.dialogs()
			}, 960, 470)
			settleFrames(t, tt, time.Second)
			if btn, ok := tt.AccessByRole(ui.RoleButton, "可用重置 ×3"); !ok || btn.Disabled {
				t.Fatal("available reset credits should expose an enabled button")
			}
			saveShotIfRequested(t, "codex-quota-before-"+mode.name, tt.Image())
			mustClick(t, tt, "可用重置 ×3")
			settleFrames(t, tt, time.Second)
			a, okA := tt.AccessByRole(ui.RoleButton, early.Title+" · "+s.quotaResetCardExpiry(early))
			b, okB := tt.AccessByRole(ui.RoleButton, late.Title+" · "+s.quotaResetCardExpiry(late))
			old, okOld := tt.AccessByRole(ui.RoleButton, past.Title+" · "+s.quotaResetCardExpiry(past))
			if !okA || !okB || !okOld || a.Disabled || b.Disabled || !old.Disabled || a.Bounds.Y >= b.Bounds.Y ||
				!tt.HasText("Codex 返回了 2 张可选卡片，共 3 张可用。") || tt.HasText("由 Codex 选卡") {
				t.Fatal("picker should order available cards by expiry and explain partial details")
			}
			saveShotIfRequested(t, "codex-quota-cards-"+mode.name, tt.Image())
			mustClick(t, tt, late.Title)
			settleFrames(t, tt, time.Second)
			if !s.needsConfirm || !tt.HasText("使用 1 次重置") || s.codexQuotaReset.busy || !strings.Contains(s.confirmLabel, s.quotaResetCardExpiry(late)) {
				t.Fatal("choosing a card should confirm that card and its expiry before spending it")
			}
			saveShotIfRequested(t, "codex-quota-confirm-"+mode.name, tt.Image())
			mustClick(t, tt, "取消")
			settleFrames(t, tt, time.Second)
			if s.needsConfirm || s.codexQuotaReset.request.IdempotencyKey != "" {
				t.Fatal("cancel must leave the reset unused")
			}
			if mode.name == "light" {
				mustClick(t, tt, "可用重置 ×3")
				settleFrames(t, tt, time.Second)
				mustClick(t, tt, late.Title)
				settleFrames(t, tt, time.Second)
				info := s.probes["codex"]
				viewContext.Post(func() {
					info.Quota.ResetCards[0].ExpiresAt = now.Add(-time.Second).Unix()
					s.bumpProbes()
				})
				tt.Frame()
				mustClick(t, tt, "使用 1 次重置")
				if !s.codexQuotaResetPicker.open || s.codexQuotaReset.busy || s.codexQuotaReset.request.IdempotencyKey != "" {
					t.Fatal("a card that expires while confirming must return to the picker")
				}
				viewContext.Post(func() {
					info.Quota.ResetCards[0] = late
					s.bumpProbes()
				})
				settleFrames(t, tt, time.Second)
				mustClick(t, tt, "取消")
				settleFrames(t, tt, time.Second)
			}

			mustClick(t, tt, "可用重置 ×3")
			settleFrames(t, tt, time.Second)
			mustClick(t, tt, late.Title)
			settleFrames(t, tt, time.Second)
			mustClick(t, tt, "使用 1 次重置")
			request := waitForResetRequest(t, calls)
			if request.CreditID != late.ID || request.Email != account.Email || request.IdempotencyKey == "" {
				t.Fatalf("confirmation applied to a different card: %+v", request)
			}
			viewContext.Post(func() {
				s.finishCodexQuotaReset(agent.QuotaResetResult{}, errors.New("request timed out"))
			})
			settleFrames(t, tt, time.Second)
			if !tt.HasText("重试重置") || !tt.HasText("剩余 26%") || s.codexQuotaReset.request != request {
				t.Fatal("an uncertain reset must retain the request key and original usage")
			}
			mustClick(t, tt, "重试重置")
			if retry := waitForResetRequest(t, calls); retry != request {
				t.Fatalf("retry changed the card or request key: %+v", retry)
			}

			after := before
			after.UsedPercent = 0
			viewContext.Post(func() {
				s.finishCodexQuotaReset(agent.QuotaResetResult{Outcome: agent.QuotaResetAlreadyRedeemed, Quota: &agent.QuotaInfo{
					ResetCredits: 2, ResetCreditsKnown: true, ResetCards: []agent.QuotaResetCredit{early},
					Credits: "47,960", Buckets: []agent.QuotaBucket{after},
				}}, nil)
			})
			tt.Frame()
			if !tt.HasText("剩余 100%") || !tt.HasText("可用重置 ×2") || s.codexQuotaReset.request.IdempotencyKey != "" {
				t.Fatal("confirmed reset should show the updated usage and available count")
			}
			if !mode.reduced {
				tt.Advance(100 * time.Millisecond)
				if !tt.FrameRequested() {
					t.Fatal("recovering quota should animate to full")
				}
				saveShotIfRequested(t, "codex-quota-refilling-"+mode.name, tt.Image())
			}
			settleFrames(t, tt, 800*time.Millisecond)
			saveShotIfRequested(t, "codex-quota-full-"+mode.name, tt.Image())
			if mode.name == "light" {
				// The service can return only a total. Let the user explicitly
				// choose the default path after the details refresh finishes.
				viewContext.Post(func() {
					info := s.probes["codex"]
					info.Quota.ResetCards = nil
					s.bumpProbes()
					s.codexQuotaResetPicker = codexQuotaResetPicker{open: true, account: agent.QuotaResetParams{Email: account.Email}}
					s.bumpCodexQuotaReset()
				})
				settleFrames(t, tt, time.Second)
				if !tt.HasText("Codex 暂未提供卡片明细。") {
					t.Fatal("the picker should report when only the total is available")
				}
				mustClick(t, tt, "由 Codex 选卡")
				settleFrames(t, tt, time.Second)
				if !s.needsConfirm || s.codexQuotaReset.busy || !strings.Contains(s.confirmLabel, "本次使用的卡将由 Codex 选择。") {
					t.Fatal("the count-only path should identify server selection in its confirmation")
				}
			}
		})
	}
}

func waitForResetRequest(t *testing.T, calls <-chan agent.QuotaResetParams) agent.QuotaResetParams {
	t.Helper()
	select {
	case req := <-calls:
		return req
	case <-time.After(3 * time.Second):
		t.Fatal("reset did not reach the local daemon")
		return agent.QuotaResetParams{}
	}
}
