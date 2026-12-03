package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// thoughtCountChip renders the flat "思考 N 次" metadata item (no pill border, no particle orb).
func (s *desktop) thoughtCountChip(c *ui.Context, p palette, runtimeID, key string, n int) {
	_ = runtimeID
	lbl := s.tr("Thought")
	if n > 1 {
		if s.isZH() {
			lbl = fmt.Sprintf("思考 %d 次", n)
		} else {
			lbl = fmt.Sprintf("%d thoughts", n)
		}
	}
	ui.Row(c.Key(key)).Height(20).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
		ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle.Alpha(0.60)).SingleLine().Shrink(0)
		ui.Icon(c, kubai.Brain()).Size(12, 12).FontSize(12).TextColor(p.IconMuted).Shrink(0)
		ui.Text(c, lbl).FontSize(12).FontWeight(500).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
	})
}

func (s *desktop) liveStatusRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	liveUsage, hasLiveUsage := usageForRun(v.history, run.ID)
	active := run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling

	if run.State == domain.NeedsReconcile && p.Nebula {
		// Spec 5.6, 04-workbench-needs-confirm: Full-width Accent2 45% card with unknown outcome badge & actions.
		ui.Column(c.Key(row.key)).FillWidth().Padding(14, 16).Radius(14).Gap(10).
			Background(p.Surface).Border(1, p.Accent2.Alpha(0.45)).Children(func() {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.CircleHelp()).FontSize(16).TextColor(p.Accent2).Shrink(0)
				ui.Text(c, s.tr("Needs reconciliation")+" · "+s.tr("Stopped when the application closed.")).
					FontSize(13).FontWeight(640).TextColor(p.Text).Grow(1).MinWidth(0)
				nebulaStatusPill(c, s.tr("Outcome unknown"), p.Accent2)
			})
			if detail := strings.TrimSpace(run.Detail); detail != "" {
				ui.Text(c, detail).FontSize(12.5).LineHeight(1.5).TextColor(p.TextMuted).Selectable()
			}
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
				nebulaGradientButton(c, p, "ack-reconcile", s.tr("I checked the worktree, resume queue."), kubai.Check(), 30, false, func() {
					s.changeRun("run.reconcile", run.ID)
				})
				nebulaSecondaryButton(c, p, "reconcile-term-"+run.ID, s.tr("Open terminal"), kubai.Terminal(), 30, false, func() {
					s.prefs.ShowChecks = true
					s.prefs.BottomTab = 1
					s.openTerminal(t.ID)
				})
				ui.Spacer(c)
				skipBtn := ui.ButtonBase(c.Key("reconcile-skip-"+run.ID)).Label(s.tr("Skip unconfirmed turn")).
					Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				if skipBtn.Hovered() {
					skipBtn.Background(p.SurfaceHover)
				}
				skipBtn.Children(func() {
					ui.Icon(c, kubai.SkipForward()).FontSize(12.5).TextColor(p.TextMuted).Shrink(0)
					ui.Text(c, s.tr("Skip unconfirmed turn")).FontSize(12).TextColor(p.TextMuted).SingleLine()
				}).OnClick(func() {
					s.changeRun("run.reconcile", run.ID)
				})
			})
		})
		return
	}

	ui.Row(c.Key(row.key)).FillWidth().Height(28).Gap(8).AlignItems(ui.Center).Padding(0, 2).Children(func() {
		_, subs := s.collectSubagentsForRun(v.history, run.ID, t.Runtime)
		zh := s.isZH()
		agentTitle := runtimeName(t.Runtime)

		if active {
			// V1 Breathing Trace top agent identity row: lightweight brand mark + agent name +
			// optional subagent panel toggle; the sole live orb, status text, timer, and [Esc] 中断
			// live in v1NowLine at the bottom of the active turn (SPEC §5.1, §5.5).
			ui.Row(c.Key(row.key + "/live-hdr")).Height(26).Gap(7).AlignItems(ui.Center).Shrink(0).Children(func() {
				ui.Box(c).Size(20, 20).Radius(6).Center().Shrink(0).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					runtimeLogo(c, t.Runtime, 12.5)
				})
				ui.Text(c, agentTitle).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()

				if len(subs) > 0 {
					ui.Box(c).Width(1).Height(13).Background(p.Border).Shrink(0)
					subBtn := ui.ButtonBase(c.Key(row.key+"/subs-toggle")).Label(s.tr("Toggle subagents panel")).
						Height(22).Padding(0, 7, 0, 5).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if s.subagentPanelOpen {
						subBtn.Background(p.Primary.Alpha(0.14))
					} else if subBtn.Hovered() {
						subBtn.Background(p.SurfaceHover)
					}
					subBtn.Children(func() {
						stackedSubagentLogos(c, p, row.key+"/subs-logos", subs, 15, 3)
						subTxt := fmt.Sprintf("%d %s", len(subs), s.tr("subagents"))
						if !zh && len(subs) == 1 {
							subTxt = "1 subagent"
						}
						ui.Text(c, subTxt).FontSize(11).FontWeight(580).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						s.subagentPanelOpen = !s.subagentPanelOpen
					})
					overlay.Tooltip(c, subBtn, s.tr("Toggle subagents panel"), overlay.TooltipProps{})
				}
			})
		} else {
			avatar := ui.Box(c).Size(22, 22).Radius(7).Center().Shrink(0).
				Background(p.SurfaceRaised).Border(1, p.Border)
			avatar.Children(func() {
				runtimeLogoTinted(c, t.Runtime, 13.5, p.Text)
			})
			ui.Icon(c, kubai.TriangleAlert()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.Warning).Shrink(0)
			ui.Text(c, agentTitle+" · "+s.state(run.State)).FontSize(12.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
		}
		s.turnHooks(c, p, row.key, row.hooks, active)
		s.turnWarnings(c, p, row.key, row.warnings)

		if active {
			hairline := p.BorderSubtle
			if p.Dark {
				hairline = p.Border.Alpha(0.68)
			}
			ui.Box(c).Grow(1).MinWidth(16).Height(1).Background(hairline)
		} else {
			ui.Spacer(c)
		}

		if hasLiveUsage && (liveUsage.TokensPerSec > 0 || liveUsage.OutputTokens > 0) {
			livePill := ui.Row(c.Key("live-speed-"+run.ID)).Height(24).Padding(0, 8).Gap(6).Radius(7).
				AlignItems(ui.Center).Shrink(0).Background(p.Surface).Border(1, p.BorderSubtle)
			sessionSnap := false
			scrolling := false
			if v := s.sessions[run.ThreadID]; v != nil {
				sessionSnap = v.snapStreamOnEnter
				scrolling = c.Now().Before(v.scrollUntil)
			}
			snapLive := s.bgResumeSnap || sessionSnap || scrolling || c.Preferences().ReduceMotion || s.prefs.ReduceMotion
			var animTPS float64
			var animOut int64
			if snapLive {
				animTPS = float64(livePill.Jump("live-tps", float32(liveUsage.TokensPerSec)))
				animOut = int64(livePill.Jump("live-out", float32(liveUsage.OutputTokens)) + 0.5)
			} else {
				animTPS = float64(livePill.Spring("live-tps", float32(liveUsage.TokensPerSec), ui.SpringOptions{
					Duration:  220 * time.Millisecond,
					Bounce:    0.04,
					Precision: 0.1,
				}))
				animOut = int64(livePill.Spring("live-out", float32(liveUsage.OutputTokens), ui.SpringOptions{
					Duration:  220 * time.Millisecond,
					Bounce:    0.04,
					Precision: 0.5,
				}) + 0.5)
			}
			if animTPS < 0 {
				animTPS = 0
			}
			if animOut < 0 {
				animOut = 0
			}
			effTier := domain.EffectiveServiceTier(domain.ServiceTier(liveUsage.ServiceTier), domain.TierStandard)
			livePill.Children(func() {
				ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Success).Shrink(0)
				if animTPS > 0 {
					ui.Text(c, formatSpeedTPS(animTPS)).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(11).FontWeight(580).TextColor(p.TextMuted).SingleLine()
				}
				if animOut > 0 {
					if animTPS > 0 {
						ui.Text(c, "·").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
					ui.Text(c, formatTokenCount(animOut)+" tok").Font(p.CodeFont).FontFeatures("tnum").
						FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
				}
				if effTier != domain.TierStandard {
					_, _, tierFg, tierIc := speedTierColors(p, effTier)
					ui.Box(c).Width(1).Height(10).Background(p.Border).Shrink(0)
					ui.Row(c).Gap(3.5).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Icon(c, tierIc).Size(10.5, 10.5).FontSize(10.5).TextColor(tierFg).Shrink(0)
						ui.Text(c, s.speedTierLabel(effTier)).FontSize(10.5).FontWeight(580).TextColor(tierFg).SingleLine()
					})
				}
			})
			if tip := s.formatUsageTooltip(liveUsage); tip != "" {
				overlay.Tooltip(c, livePill, tip, overlay.TooltipProps{})
			}
		}

		if run.State == domain.NeedsReconcile {
			lobeBtn(c, p, "ack-reconcile", s.tr("Acknowledge unknown result"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    kubai.TriangleAlert(),
			}).OnClick(func() {
				s.ask(s.tr("I inspected the worktree and want to unblock queued work."), func() {
					s.changeRun("run.reconcile", run.ID)
				})
			})
		}
	})
}

type turnWarningsState struct {
	open, pinned, dismissed bool
	closeAt                 time.Time
}

func (s *desktop) turnWarnings(c *ui.Context, p palette, key string, messages []string) {
	if len(messages) == 0 {
		return
	}
	icon := ui.ButtonBase(c.Key(key+"/warnings")).Label(s.tr("Warning")).
		Size(22, 19).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
	state := ui.Local(icon, "warnings", func() turnWarningsState { return turnWarningsState{} })
	hovered := icon.Hovered()
	if !hovered {
		state.dismissed = false
	}
	if icon.Clicked() {
		state.pinned = !state.pinned
		state.open = state.pinned
		state.dismissed = !state.pinned
	}
	if hovered && !state.dismissed {
		state.open = true
	}
	if hovered || state.open || icon.FocusVisible() {
		icon.Background(p.Warning.Alpha(0.12))
	}
	icon.Children(func() {
		icFg := p.Warning.Alpha(0.84)
		if hovered || state.open {
			icFg = p.Warning
		}
		ui.Icon(c, kubai.TriangleAlert()).FontSize(12.5).TextColor(icFg)
	})

	panel := ui.PopoverBase(c.Key(key+"/warning-popover"), icon, &state.open, func(panel ui.Element) {
		width, height := c.Size()
		panel.AttachTo(icon, ui.AnchorTopStart, ui.AnchorBottomStart).Margin(0, 0, 5, 0).AttachedOrigin().
			Width(min(400, max(0, width-20))).Padding(5).Radius(12).Clip().
			Material(liquidPopoverMaterial(p, s.themeWave.active)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 12, 30, 0, liquidGlassShadow(p)).Transition(s.upwardPopupTransition(c))
		ui.Scroll(c.Key(key + "/warning-list")).Label(s.tr("Warnings in this turn")).
			MaxHeight(min(280, max(0, height-48))).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).KeepScrollbars(true).Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				for i, message := range messages {
					if i > 0 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					}
					ui.Text(c, message).FillWidth().Padding(7, 8).
						FontSize(12).LineHeight(1.4).TextColor(p.Text).Selectable()
				}
			})
		})
	})
	panelHovered := panel.Hovered()
	switch {
	case panel.Dismissed():
		*state = turnWarningsState{dismissed: hovered}
		c.After(0)
	case !state.open || state.pinned || hovered || panelHovered:
		state.closeAt = time.Time{}
	default:
		now := c.Now()
		if state.closeAt.IsZero() {
			// Leave a short gap for the pointer to move from the icon into the panel.
			state.closeAt = now.Add(180 * time.Millisecond)
		}
		remaining := state.closeAt.Sub(now)
		if remaining <= 0 {
			state.open = false
		}
		c.After(max(0, remaining))
	}
	icon.Expanded(state.open)
}

func (s *desktop) foldedPreambleEntry(c *ui.Context, t domain.Thread, e domain.Entry) {
	body := strings.TrimSpace(e.Text)
	if body == "" {
		return
	}
	ui.Column(c.Key("folded-asst-"+e.ID)).FillWidth().MinWidth(0).Padding(4, 2).Children(func() {
		s.chatMarkdown(c, t, e.ID+"/folded-md", body, lmarkdown.MarkdownProps{
			Variant:    lmarkdown.Chat,
			FontSize:   13,
			LineHeight: 1.5,
		})
	})
}

func (s *desktop) queuedStack(c *ui.Context, p palette, t domain.Thread, v *sessionView, queued []domain.Run) {
	dashedBorder := p.BorderStrong
	if !p.Dark {
		dashedBorder = ui.RGB(0xC6, 0xCA, 0xD2)
	}
	bubbleBg := p.Surface.Alpha(0.45)
	if !p.Dark {
		bubbleBg = p.Canvas
	}

	reduceMotion := s.reduceMotion(c)
	stackCol := ui.Column(c.Key("queue-stack-col-" + t.ID)).FillWidth().AlignItems(ui.End).Gap(10)
	expanded := !(v.queueCollapsed && len(queued) > 1)
	expProg := s.animatedDisclosureProgress(stackCol, "queue-stack-exp", expanded, reduceMotion)

	stackCol.Children(func() {
		if len(queued) > 1 {
			s.animatedDisclosureBody(c, stackCol, "queue-summary-"+t.ID, !expanded, 1-expProg, func() {
				ui.Column(c).FillWidth().AlignItems(ui.End).Children(func() {
					summary := ui.ButtonBase(c.Key("queue-collapsed-summary")).Label(s.tr("Expand")).
						MaxWidth(580).Padding(9, 14).Radius(16).Gap(8).AlignItems(ui.Center).
						Background(bubbleBg).Border(1, dashedBorder).BorderStyle(ui.BorderDashed).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					v.animateSentMessage(c, summary, queued[len(queued)-1].ID)
					if summary.Hovered() {
						summary.Background(p.SurfaceHover.Alpha(0.75))
					}
					summary.Children(func() {
						ui.Icon(c, kubai.Clock()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
						ui.Text(c, fmt.Sprintf("%d %s", len(queued), s.tr("queued messages"))).
							FontSize(12.5).FontWeight(560).TextColor(p.TextMuted).SingleLine().Shrink(0)
						rawPreview := queued[0].Input
						if pm, ok := domain.ParsePeerMessage(rawPreview); ok {
							sender, _, _, _ := s.resolvePeerSender(pm, "")
							rawPreview = fmt.Sprintf("[%s · %s] %s", s.tr("Peer session"), sender, pm.Body)
						}
						if preview := strings.TrimSpace(strings.ReplaceAll(rawPreview, "\n", " ")); preview != "" {
							ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, preview).FontSize(12.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(300)
						}
					}).OnClick(func() { v.queueCollapsed = false })
				})
			})
		}

		s.animatedDisclosureBody(c, stackCol, "queue-items-"+t.ID, expanded, expProg, func() {
			ui.Column(c).FillWidth().AlignItems(ui.End).Gap(10).Children(func() {
				prevMinute := ""
				for i, item := range queued {
					r := item
					ts := ""
					if !r.CreatedAt.IsZero() {
						hhmm := r.CreatedAt.Local().Format("15:04")
						if i == 0 || hhmm != prevMinute {
							ts = hhmm
						}
						prevMinute = hhmm
					}
					s.queuedMessageItem(c, p, t, v, r, ts, bubbleBg, dashedBorder)
				}
			})
		})

		if len(queued) > 1 {
			ui.Row(c).FillWidth().Justify(ui.End).Padding(0, 4).Children(func() {
				toggleKey := "queue-collapse-btn"
				toggleLbl := s.tr("Collapse")
				if !expanded {
					toggleKey = "queue-expand-btn"
					toggleLbl = s.tr("Expand")
				}
				btn := ui.ButtonBase(c.Key(toggleKey)).Label(toggleLbl).
					Height(22).Padding(0, 6).Gap(4).Radius(6).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if btn.Hovered() {
					btn.Background(p.SurfaceHover)
				}
				btn.Children(func() {
					ui.Text(c, toggleLbl).FontSize(12).TextColor(p.TextMuted).SingleLine()
					ui.Icon(c, kubai.ChevronDown()).FontSize(13).TextColor(p.TextMuted).Shrink(0).Rotate(180 * expProg)
				}).OnClick(func() { v.queueCollapsed = !v.queueCollapsed })
			})
		}
	})
}

// styleUserMessageBubble paints the sculpted Liquid Glass user message bubble across
// all presets (Graphite silver-quartz, FireFly ivory-jade, Nebula lilac-ice) with soft
// ambient lift, crisp specular rim, and directional glass bevel.
func styleUserMessageBubble(bubble ui.Element, p palette) float32 {
	if !p.Nebula {
		bubble.Background(p.MessageSurface).Border(1, p.MessageBorder)
		return 18
	}
	const rad = radiusShell
	bubble.Radius(rad, rad, radiusBadge, rad).Draw(func(pt *ui.Painter, r ui.Rect) {
		if glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
			pt.Fill(r, p.MessageSurface, rad)
			pt.Stroke(r, p.MessageBorder, rad, 1)
			return
		}
		switch {
		case p.Mono:
			if p.Dark {
				pt.Shadow(r, rad, 0, 4, 14, 0, ui.RGBA(0, 0, 0, 0.30))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 138,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(255, 255, 255, 0.095), At: 0},
						{Color: ui.RGBA(255, 255, 255, 0.055), At: 1},
					},
				}, rad)
				pt.Stroke(r, ui.RGBA(255, 255, 255, 0.15), rad, 1)
			} else {
				pt.Shadow(r, rad, 0, 4, 14, 0, ui.RGBA(18, 24, 34, 0.075))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 138,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(255, 255, 255, 0.72), At: 0},
						{Color: ui.RGBA(236, 241, 244, 0.56), At: 1},
					},
				}, rad)
				pt.Stroke(r, ui.RGBA(255, 255, 255, 0.86), rad, 1)
			}
		case p.Spring:
			if p.Dark {
				pt.Shadow(r, rad, 0, 4, 14, 0, ui.RGBA(0, 0, 0, 0.30))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(46, 152, 140, 0.20), At: 0},
						{Color: ui.RGBA(203, 178, 125, 0.12), At: 1},
					},
				}, rad)
				pt.Stroke(r, ui.RGBA(218, 248, 242, 0.19), rad, 1)
			} else {
				pt.Shadow(r, rad, 0, 4, 14, 0, ui.RGBA(22, 88, 82, 0.085))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(244, 254, 250, 0.82), At: 0},
						{Color: ui.RGBA(228, 247, 241, 0.68), At: 0.56},
						{Color: ui.RGBA(252, 246, 234, 0.64), At: 1},
					},
				}, rad)
				pt.Stroke(r, ui.RGBA(255, 255, 255, 0.88), rad, 1)
			}
		default:
			// Nebula Glass
			if p.Dark {
				pt.Shadow(r, rad, 0, 4, 14, 0, ui.RGBA(0, 0, 0, 0.30))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(139, 92, 246, 0.22), At: 0},
						{Color: ui.RGBA(56, 189, 248, 0.13), At: 1},
					},
				}, rad)
				pt.Stroke(r, ui.RGBA(232, 226, 255, 0.19), rad, 1)
			} else {
				pt.Shadow(r, rad, 0, 4, 14, 0, ui.RGBA(46, 32, 118, 0.085))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(248, 246, 255, 0.84), At: 0},
						{Color: ui.RGBA(234, 230, 254, 0.68), At: 0.56},
						{Color: ui.RGBA(228, 244, 254, 0.62), At: 1},
					},
				}, rad)
				pt.Stroke(r, ui.RGBA(255, 255, 255, 0.88), rad, 1)
			}
		}
		paintLiquidGlassBevel(pt, r, rad, p, false)
	})
	return rad
}

func (s *desktop) queuedMessageItem(
	c *ui.Context, p palette, t domain.Thread, v *sessionView,
	r domain.Run, timestamp string,
	bubbleBg, dashedBorder ui.Color,
) {
	item := ui.Column(c.Key("queued-item-" + r.ID)).FillWidth().AlignItems(ui.End).Gap(4)
	active, hasActive := s.active(t.ID)
	promotion := app.QueuePromotionFor(r, t, active)
	sendNowTip := s.tr("Move to front of queue")
	switch promotion.Mode {
	case app.PromoteSteer:
		sendNowTip = s.tr("Inject as steering message into active turn")
	case app.PromoteInterrupt:
		sendNowTip = s.tr("Interrupt active turn and run next")
	}
	// When a message was just sent on an idle thread, Claim() promotes it from Queued -> Dispatching
	// within ~15ms. Render it directly in its settled solid user-bubble look during that brief window
	// so large image bubbles never flash a dashed queue card + action bar before solidifying.
	seamlessImmediate := r.ID == v.sentMessage.runID && v.sentMessage.expectImmediate && !hasActive &&
		!v.sentMessage.acceptedAt.IsZero() && time.Since(v.sentMessage.acceptedAt) < 500*time.Millisecond
	item.Children(func() {
		if seamlessImmediate {
			txt := strings.TrimSpace(r.Input)
			hasAtts := len(r.Attachments) > 0
			bubble := ui.Column(c.Key("queued-imm-"+r.ID)).Gap(8).MinWidth(0).MaxWidth(580).Padding(10, 15).Radius(18, 18, 6, 18)
			sentActive, sentProg := v.animateSentMessage(c, bubble, r.ID)
			sheenRad := styleUserMessageBubble(bubble, p)
			if hasAtts && txt == "" && len(r.Skills) == 0 && len(r.Delegations) == 0 {
				bubble.Padding(6).Radius(14)
				sheenRad = 14
			} else if hasAtts {
				bubble.Padding(7, 7, 10, 7).Radius(16, 16, 6, 16)
				sheenRad = 14
			}
			if sentActive && !c.Preferences().ReduceMotion && !s.prefs.ReduceMotion {
				paintBubbleLaunchSheen(bubble, p, sheenRad, sentProg, false)
			}
			bubble.Children(func() {
				s.messageDelegationBadges(c, p, "q-"+r.ID, r.Delegations)
				if len(r.Skills) > 0 {
					s.messageSkillBadges(c, p, "q-"+r.ID, r.Skills)
				}
				if hasAtts {
					s.messageAttachmentGrid(c, p, "q-"+r.ID, r.Attachments)
				}
				if txt != "" {
					qTxtKey := r.ID + "/q-txt"
					txtWrap := ui.Column(c.Key(qTxtKey + "-wrap"))
					if hasAtts {
						txtWrap.Padding(0, 6)
					}
					var txtEl ui.Element
					txtWrap.Children(func() {
						txtEl = ui.Text(c.Key(qTxtKey), txt).FontSize(p.ChatFontSize).LineHeight(1.56).TextColor(p.Text).Selectable()
						s.renderMessageAnnotationPins(c, p, t.ID, qTxtKey, txtWrap)
					})
					s.attachSelectableTextMenu(c, p, txtEl, t.ID, qTxtKey, txt)
				}
			})
			// Match user-msg copy-row height (24px - 6px margin) so handoff to input entry has 0px shift.
			ui.Box(c).Height(18)
			return
		}
		if v.editingQueueID == r.ID {
			qHasEditPayload := len(r.Delegations) > 0 || len(r.Attachments) > 0 || len(r.Skills) > 0
			card := ui.Column(c.Key("queued-edit-card-"+r.ID)).FillWidth().MaxWidth(580).Padding(10, 12, 8, 12).Radius(16).
				Gap(8).Background(p.SurfaceRaised).Border(1, p.Accent.Alpha(0.75)).Shadow(0, 4, 14, 0, p.Shadow)
			card.Children(func() {
				s.messageDelegationBadges(c, p, "queued-edit-"+r.ID, r.Delegations)
				editor := *ui.Local(card, "draftEditor", func() *composerDraftEditor { return &composerDraftEditor{} })
				editor.textArea(c.Key("queued-edit-ta-"+r.ID), p, &v.editingQueueDraft, nil).
					Label(s.tr("Edit")).FillWidth().Lines(2, 6).Padding(2, 2).
					FontSize(13.5).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
					OnTextKey(editor.keyHandler(&v.editingQueueDraft, func(key ui.TextKey) bool {
						if key.Key == ui.KeyEscape {
							s.cancelEditQueued(v)
							return true
						}
						if key.Key == ui.KeyEnter && key.Mods == ui.Cmd {
							s.saveEditQueued(v)
							return true
						}
						return false
					}))
				ui.Row(c).FillWidth().Justify(ui.End).Gap(6).AlignItems(ui.Center).Children(func() {
					lobeBtn(c, p, "queued-edit-cancel-"+r.ID, s.tr("Cancel"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
					}).OnClick(func() { s.cancelEditQueued(v) })
					lobeBtn(c, p, "queued-edit-save-"+r.ID, s.tr("Save"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Disabled: (!qHasEditPayload && strings.TrimSpace(v.editingQueueDraft) == "") || len(v.editingQueueDraft) > app.MaxInput,
					}).OnClick(func() { s.saveEditQueued(v) })
				})
			})
			return
		}

		// Dashed rounded queued message bubble
		qTxt := strings.TrimSpace(r.Input)
		qPeer, qIsPeer := domain.ParsePeerMessage(qTxt)
		qHasAtts := len(r.Attachments) > 0
		qBorder := dashedBorder
		if qIsPeer {
			qBorder = p.Info.Alpha(0.45)
		}
		qBubble := ui.Column(c.Key("queued-bub-"+r.ID)).MaxWidth(580).Gap(8).Padding(9, 14).Radius(18).
			Background(bubbleBg).Border(1, qBorder).BorderStyle(ui.BorderDashed)
		if qIsPeer {
			qBubble.Radius(14)
		}
		sentActive, sentProg := v.animateSentMessage(c, qBubble, r.ID)
		qRad := float32(18)
		if qIsPeer {
			qRad = 14
		}
		if qHasAtts && qTxt == "" && len(r.Skills) == 0 && len(r.Delegations) == 0 {
			qBubble.Padding(6).Radius(14)
			qRad = 14
		} else if qHasAtts {
			qBubble.Padding(7, 7, 10, 7).Radius(16)
			qRad = 16
		}
		if sentActive && !c.Preferences().ReduceMotion && !s.prefs.ReduceMotion {
			paintBubbleLaunchSheen(qBubble, p, qRad, sentProg, false)
		}
		qBubble.Children(func() {
			if qIsPeer {
				senderTitle, senderRT, _, _ := s.resolvePeerSender(qPeer, "")
				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Row(c).Height(19).Padding(0, 6).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(p.Info.Alpha(0.14)).Children(func() {
						ui.Icon(c, kubai.Link2()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.Info).Shrink(0)
						ui.Text(c, s.tr("Peer session")).FontSize(10.5).FontWeight(600).TextColor(p.Info).SingleLine()
					})
					ui.Text(c, s.tr("From")).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
					if senderRT != "" {
						runtimeLogo(c, senderRT, 11.5)
					}
					ui.Text(c, senderTitle).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(300)
				})
				ui.Box(c).FillWidth().Height(1).Background(p.Info.Alpha(0.16))
				qTxt = strings.TrimSpace(qPeer.Body)
			}
			s.messageDelegationBadges(c, p, "q-"+r.ID, r.Delegations)
			if len(r.Skills) > 0 {
				s.messageSkillBadges(c, p, "q-"+r.ID, r.Skills)
			}
			if qHasAtts {
				s.messageAttachmentGrid(c, p, "q-"+r.ID, r.Attachments)
			}
			if qTxt != "" {
				qpTxtKey := r.ID + "/qp-txt"
				txtWrap := ui.Column(c.Key(qpTxtKey + "-wrap"))
				if qHasAtts {
					txtWrap.Padding(0, 6)
				}
				var txtEl ui.Element
				txtWrap.Children(func() {
					txtEl = ui.Text(c.Key(qpTxtKey), qTxt).FontSize(13.5).LineHeight(1.5).TextColor(p.Text.Alpha(0.88)).Selectable()
					s.renderMessageAnnotationPins(c, p, t.ID, qpTxtKey, txtWrap)
				})
				s.attachSelectableTextMenu(c, p, txtEl, t.ID, qpTxtKey, qTxt)
			}
		})

		// Subtle right-aligned inline action bar: [HH:MM] [↑ Send now] [✎] [×]
		qActions := ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(0, 4)
		if sentActive && sentProg < 0.78 {
			qActions.Opacity(0)
		}
		qActions.Children(func() {
			if timestamp != "" {
				ui.Text(c, timestamp).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Margin(0, 4, 0, 0)
			}

			sendNow := ui.ButtonBase(c.Key("queued-send-now-"+r.ID)).Label(s.tr("Send now")).
				Height(22).Padding(0, 6).Gap(4).Radius(6).AlignItems(ui.Center).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			fg := p.TextMuted
			if sendNow.Hovered() {
				sendNow.Background(p.SurfaceHover)
				fg = p.Text
			}
			sendNow.Children(func() {
				ui.Icon(c, kubai.ArrowUp()).FontSize(12).TextColor(fg).Shrink(0)
				ui.Text(c, s.tr("Send now")).FontSize(12).FontWeight(500).TextColor(fg).SingleLine()
			}).OnClick(func() { s.promoteQueued(t, r, promotion) })
			overlay.Tooltip(c, sendNow, sendNowTip, overlay.TooltipProps{})

			editBtn := ui.ButtonBase(c.Key("queued-edit-"+r.ID)).Label(s.tr("Edit")).
				Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
			editFg := p.TextMuted
			if editBtn.Hovered() {
				editBtn.Background(p.SurfaceHover)
				editFg = p.Text
			}
			editBtn.Children(func() {
				ui.Icon(c, kubai.Pencil()).FontSize(12.5).TextColor(editFg)
			}).OnClick(func() { s.startEditQueued(v, r) })
			overlay.Tooltip(c, editBtn, s.tr("Edit"), overlay.TooltipProps{})

			delBtn := ui.ButtonBase(c.Key("queued-cancel-"+r.ID)).Label(s.tr("Remove from queue")).
				Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
			delFg := p.TextMuted
			if delBtn.Hovered() {
				delBtn.Background(p.DangerSurface)
				delFg = p.Danger
			}
			delBtn.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(13).TextColor(delFg)
			}).OnClick(func() { s.cancelQueued(t, r) })
			overlay.Tooltip(c, delBtn, s.tr("Remove from queue"), overlay.TooltipProps{})
		})
	})
}

func latestUsageMetrics(history []domain.Entry) (domain.UsageMetrics, bool) {
	for i := len(history) - 1; i >= 0; i-- {
		if history[i].Kind == "usage" && strings.TrimSpace(history[i].Text) != "" {
			if m, ok := domain.ParseUsage(history[i].Text); ok {
				return m, true
			}
		}
	}
	return domain.UsageMetrics{}, false
}

func usageForRun(history []domain.Entry, runID string) (domain.UsageMetrics, bool) {
	if runID == "" {
		return domain.UsageMetrics{}, false
	}
	for i := len(history) - 1; i >= 0; i-- {
		if history[i].RunID == runID && history[i].Kind == "usage" && strings.TrimSpace(history[i].Text) != "" {
			if m, ok := domain.ParseUsage(history[i].Text); ok {
				return m, true
			}
		}
	}
	return domain.UsageMetrics{}, false
}

func formatTokenCount(n int64) string {
	switch {
	case n >= 1_000_000:
		return fmt.Sprintf("%.1fM", float64(n)/1_000_000)
	case n >= 1_000:
		return fmt.Sprintf("%.1fk", float64(n)/1_000)
	default:
		return fmt.Sprintf("%d", n)
	}
}

func formatSpeedTPS(tps float64) string {
	if tps >= 100 {
		return fmt.Sprintf("%.0f tok/s", tps)
	}
	return fmt.Sprintf("%.1f tok/s", tps)
}

func (s *desktop) formatUsageTooltip(m domain.UsageMetrics) string {
	parts := make([]string, 0, 6)
	if m.TokensPerSec > 0 {
		lbl := s.tr("Output speed") + " " + formatSpeedTPS(m.TokensPerSec)
		if m.Estimated {
			lbl += " (" + s.tr("Live estimate") + ")"
		}
		parts = append(parts, lbl)
	}
	if m.OutputTokens > 0 {
		parts = append(parts, s.tr("Output")+" "+formatTokenCount(m.OutputTokens)+" tok")
	}
	if m.TotalTokens > 0 {
		parts = append(parts, s.tr("Total")+" "+formatTokenCount(m.TotalTokens)+" tok")
	}
	if hitPct, ok := m.CacheHitRate(); ok {
		parts = append(parts, fmt.Sprintf("%s %.1f%% (%s %s)", s.tr("Cache hit"), hitPct, s.tr("Read"), formatTokenCount(m.CacheReadTokens)))
	}
	if m.DurationMs > 0 {
		parts = append(parts, fmt.Sprintf("%s %.1fs", s.tr("Duration"), float64(m.DurationMs)/1000.0))
	}
	if m.ServiceTier == string(domain.TierFast) {
		parts = append(parts, "Fast")
	} else if m.ServiceTier == string(domain.TierUltrafast) {
		parts = append(parts, "Ultrafast")
	}
	return strings.Join(parts, " · ")
}

func isFirstAssistantInRun(history []domain.Entry, e domain.Entry) bool {
	if e.RunID == "" {
		return true
	}
	for _, item := range history {
		if item.RunID == e.RunID && item.Kind == "assistant" && strings.TrimSpace(item.Text) != "" {
			return item.ID == e.ID
		}
	}
	return true
}

func (s *desktop) entry(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	e := row.entry
	isRunActive := false
	if r, ok := s.run(e.RunID); ok && (r.State == domain.Running || r.State == domain.Dispatching) {
		isRunActive = true
	}

	switch e.Kind {
	case "input":
		if pm, ok := domain.ParsePeerMessage(e.Text); ok {
			s.peerMessageBubble(c, p, v, e, pm, false, false)
			return
		}
		label := s.tr("You")
		if e.Title != "User" && e.Title != "" {
			label = s.tr(e.Title)
		}
		body := strings.TrimSpace(e.Text)
		ui.Column(c.Key("user-msg-"+e.ID)).FillWidth().AlignItems(ui.End).Margin(0, 0, -6, 0).Children(func() {
			// Shrink-wrapped bubble + reserved copy footer row so hovering ONLY the bubble
			// fades in the copy icon smoothly with zero vertical layout shift.
			bubbleWrap := ui.Column(c.Key("user-wrap-" + e.ID)).AlignItems(ui.End).MaxWidth(580).Gap(0)
			bubbleWrap.Children(func() {
				bubble := ui.Column(c.Key("user-bub-"+e.ID)).Gap(8).MinWidth(0).MaxWidth(580).Padding(10, 15).Radius(18, 18, 6, 18)
				sentActive, sentProg := v.animateSentMessage(c, bubble, e.RunID)
				promoteActive, promoteProg := false, float32(1)
				if !sentActive {
					promoteActive, promoteProg = v.animateQueuePromotion(c, bubble, e.RunID)
				}
				sheenRad := styleUserMessageBubble(bubble, p)
				hasAtts := len(e.Attachments) > 0
				if body == "" && hasAtts && len(e.Skills) == 0 && len(e.Delegations) == 0 && (e.Title == "" || e.Title == "User") {
					bubble.Padding(6).Radius(14)
					sheenRad = 14
				} else if hasAtts {
					bubble.Padding(7, 7, 10, 7).Radius(16, 16, 6, 16)
					sheenRad = 14
				}
				if !c.Preferences().ReduceMotion && !s.prefs.ReduceMotion {
					if promoteActive {
						paintBubbleLaunchSheen(bubble, p, sheenRad, promoteProg, true)
					} else if sentActive {
						paintBubbleLaunchSheen(bubble, p, sheenRad, sentProg, false)
					}
				}
				bubble.Children(func() {
					if e.Title != "User" && e.Title != "" {
						display.Tag(c, label, display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
					}
					s.messageDelegationBadges(c, p, e.ID, e.Delegations)
					if len(e.Skills) > 0 {
						s.messageSkillBadges(c, p, e.ID, e.Skills)
					}
					if hasAtts {
						s.messageAttachmentGrid(c, p, e.ID, e.Attachments)
					}
					if body != "" {
						bodyTxtKey := e.ID + "/body-txt"
						txtWrap := ui.Column(c.Key(bodyTxtKey + "-wrap"))
						if hasAtts {
							txtWrap.Padding(0, 6)
						}
						var txtEl ui.Element
						txtWrap.Children(func() {
							txtEl = ui.Text(c.Key(bodyTxtKey), body).FontSize(p.ChatFontSize).LineHeight(1.56).TextColor(p.Text).Selectable()
							s.renderMessageAnnotationPins(c, p, t.ID, bodyTxtKey, txtWrap)
						})
						s.attachSelectableTextMenu(c, p, txtEl, t.ID, bodyTxtKey, body)
					}
					if r, ok := s.run(e.RunID); ok && r.State == domain.Queued {
						ui.Row(c).Justify(ui.End).Gap(6).AlignItems(ui.Center).Children(func() {
							display.Tag(c, s.tr("Queued"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
							lobeBtn(c, p, e.ID+"/remove", s.tr("Withdraw"), btnOpts{
								Variant: action.Text,
								Size:    ltheme.Small,
								Danger:  true,
							}).OnClick(func() { s.changeRun("run.cancel", e.RunID) })
						})
					}
				})

				showCopy := body != "" && (bubbleWrap.Hovered() || bubbleWrap.FocusWithin())
				copyOpTarget := float32(0)
				if showCopy {
					copyOpTarget = 1
				}
				copyOp := bubbleWrap.Animate("copy-op", copyOpTarget, 140*time.Millisecond)
				copyRow := ui.Row(c).Height(24).Justify(ui.End).AlignItems(ui.Center).Padding(2, 4, 0, 4).Opacity(copyOp)
				if !showCopy {
					copyRow.PassThrough()
				}
				copyRow.Children(func() {
					if body != "" {
						action.CopyButton(c.Key(e.ID+"/copy-input"), body, action.CopyButtonProps{Size: ltheme.Small})
					}
				})
			})
		})

	case "reasoning":
		s.reasoningBlock(c, p, t, v, reasoningRowEntries(row), isRunActive, true)

	case "assistant":
		if strings.TrimSpace(e.Text) == "" {
			return
		}
		rt := t.Runtime
		switch strings.ToLower(strings.TrimSpace(e.Title)) {
		case "codex":
			rt = "codex"
		case "claude code", "claude":
			rt = "claude"
		case "agy":
			rt = "agy"
		case "pi":
			rt = "pi"
		case "dim", "dimagent", "dimcode":
			rt = "dim"
		}
		headerName := e.Title
		if headerName == "" {
			headerName = runtimeName(rt)
		}
		isStreaming := isRunActive && row.isStreaming
		liveArrived := v != nil && v.liveArrived[e.ID]
		liveAnimate := isStreaming || liveArrived
		if liveAnimate && e.RunID != "" {
			if v.streamedRuns == nil {
				v.streamedRuns = make(map[string]bool, 8)
			}
			v.streamedRuns[e.RunID] = true
		}
		// During an active run, the live work bar already represents agent identity; on settled
		// turns show the header once (avoiding repeated avatar headers across multi-paragraph turns).
		showHeader := !isRunActive && row.forceHeader

		msgReduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
		appearK, seenLive := s.messageAppear(c, e.ID, liveAnimate, msgReduceMotion)
		asstCol := ui.Column(c.Key("asst-msg-"+e.ID)).Gap(7).Padding(2, 2).MinWidth(0).FillWidth()
		if appearK < 1 {
			asstCol.Opacity(appearK)
		}
		asstCol.Children(func() {
			var m domain.UsageMetrics
			hasUsage := !isRunActive && row.usage != nil
			if hasUsage {
				m = *row.usage
			}
			showUsage := hasUsage && (m.TokensPerSec > 0 || m.TotalTokens > 0 || m.OutputTokens > 0)
			showHeaderCopy := showHeader && !isStreaming && !showUsage && (asstCol.Hovered() || asstCol.FocusWithin())

			if showHeader {
				ui.Row(c).FillWidth().Height(24).AlignItems(ui.Center).Gap(8).Children(func() {
					avatar := ui.Box(c).Size(22, 22).Radius(7).Center().Shrink(0).
						Background(p.SurfaceRaised).Border(1, p.Border)
					avatar.Children(func() {
						runtimeLogo(c, rt, 13.5)
					})
					ui.Text(c, headerName).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()
					s.turnWarnings(c, p, row.key, row.warnings)
					s.turnHooks(c, p, row.key, row.hooks, isStreaming)
					ui.Spacer(c)
					if !isStreaming && !showUsage {
						opTarget := float32(0)
						if showHeaderCopy {
							opTarget = 1
						}
						copyOp := asstCol.Animate("asst-hdr-copy", opTarget, 140*time.Millisecond)
						copyBox := ui.Row(c).AlignItems(ui.Center).Shrink(0).Opacity(copyOp)
						if !showHeaderCopy {
							copyBox.PassThrough()
						}
						copyBox.Children(func() {
							action.CopyButton(c.Key(e.ID+"/copy-asst-hdr"), normalizeMarkdownDirectives(e.Text), action.CopyButtonProps{Size: ltheme.Small})
						})
					}
				})
			}

			mdEl := s.chatMarkdown(c, t, e.ID+"/md", strings.TrimRight(e.Text, " \t\r\n"), lmarkdown.MarkdownProps{
				Variant:               lmarkdown.Chat,
				FontSize:              p.ChatFontSize,
				LineHeight:            1.64,
				FullFeaturedCodeBlock: true,
				Animated:              liveAnimate && !msgReduceMotion,
				Smoothing:             lmarkdown.Silky,
				Granularity:           lmarkdown.ByWord,
			})
			if liveArrived {
				// One-shot kick: streamPacer (liveSeen) & fadeUntil now carry the entire
				// liquid reveal and 680ms ink bloom to completion and settle cleanly at 0 FPS.
				delete(v.liveArrived, e.ID)
			}
			revealed := !isStreaming && chatMarkdownRevealed(mdEl)
			if v.entryRevealing == nil {
				v.entryRevealing = make(map[string]bool, 16)
			}
			if revealed {
				delete(v.entryRevealing, e.ID)
			} else {
				v.entryRevealing[e.ID] = true
			}

			if revealed && (showUsage || (!showHeader && (len(row.warnings) > 0 || len(row.hooks) > 0))) {
				showFooterCopy := asstCol.Hovered() || asstCol.FocusWithin()
				copyTarget := float32(0)
				if showFooterCopy {
					copyTarget = 1
				}
				copyOp := asstCol.Animate("asst-foot-copy", copyTarget, 140*time.Millisecond)

				footRow := ui.Row(c.Key(e.ID+"/footer")).FillWidth().Height(22).AlignItems(ui.Center).Gap(7).Padding(2, 0, 0, 0)
				footAppearK, _ := s.messageAppear(c, e.ID+"/footer", (seenLive || v.seenLiveRuns[e.RunID]), msgReduceMotion)
				if footAppearK < 0.999 && !msgReduceMotion && !s.bgResumeSnap {
					footRow.Opacity(footAppearK)
				}
				footRow.Children(func() {
					if !showHeader {
						s.turnWarnings(c, p, row.key, row.warnings)
						s.turnHooks(c, p, row.key, row.hooks, isStreaming)
					}
					if showUsage {
						if m.TokensPerSec > 0 {
							ui.Row(c).AlignItems(ui.Center).Gap(4).Shrink(0).Children(func() {
								ui.Icon(c, kubai.Activity()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, formatSpeedTPS(m.TokensPerSec)).FontFeatures("tnum").
									FontSize(11).FontWeight(560).TextColor(p.TextMuted).SingleLine()
							})
						}
						var parts []string
						if m.OutputTokens > 0 {
							parts = append(parts, s.tr("Output")+" "+formatTokenCount(m.OutputTokens))
						}
						if m.TotalTokens > 0 {
							parts = append(parts, s.tr("Total")+" "+formatTokenCount(m.TotalTokens)+" tok")
						}
						if m.DurationMs > 0 {
							parts = append(parts, fmt.Sprintf("%.1fs", float64(m.DurationMs)/1000.0))
						}
						if len(parts) > 0 {
							if m.TokensPerSec > 0 {
								ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle).SingleLine()
							}
							ui.Text(c, strings.Join(parts, " · ")).FontFeatures("tnum").
								FontSize(11).TextColor(p.TextSubtle).SingleLine()
						}
						if hitPct, ok := m.CacheHitRate(); ok {
							hitLbl := fmt.Sprintf("%s %.1f%%", s.tr("Hit"), hitPct)
							if !s.isZH() {
								hitLbl = fmt.Sprintf("%.1f%% cache", hitPct)
							}
							if hitPct >= 50 {
								hitBg := p.SuccessSurface.Alpha(0.78)
								hitFg := p.Success
								if p.Dark {
									hitBg = p.Success.Alpha(0.10)
									hitFg = p.Success.Alpha(0.86)
								}
								ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
									Background(hitBg).Children(func() {
									ui.Text(c, hitLbl).FontFeatures("tnum").
										FontSize(10.5).FontWeight(540).TextColor(hitFg).SingleLine()
								})
							} else {
								if len(parts) > 0 || m.TokensPerSec > 0 {
									ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle).SingleLine()
								}
								ui.Text(c, hitLbl).FontFeatures("tnum").
									FontSize(11).FontWeight(540).TextColor(p.TextSubtle).SingleLine()
							}
						}
						if m.ServiceTier != "" {
							s.speedTierBadge(c, p, domain.ServiceTier(m.ServiceTier))
						}
					}
					ui.Spacer(c)
					copyBox := ui.Row(c).AlignItems(ui.Center).Shrink(0).Opacity(copyOp)
					if !showFooterCopy {
						copyBox.PassThrough()
					}
					copyBox.Children(func() {
						action.CopyButton(c.Key(e.ID+"/copy-asst"), normalizeMarkdownDirectives(e.Text), action.CopyButtonProps{Size: ltheme.Small})
					})
				})
			}
		})

	case "result":
		s.resultNotice(c, p, t, v, e)

	case "usage":
		if m, ok := domain.ParseUsage(e.Text); ok {
			ui.Row(c).AlignItems(ui.Center).Gap(8).Padding(0, 2).Children(func() {
				if m.TokensPerSec > 0 {
					ui.Row(c).AlignItems(ui.Center).Gap(4).Children(func() {
						ui.Icon(c, kubai.Activity()).FontSize(11.5).TextColor(p.Success).Shrink(0)
						ui.Text(c, formatSpeedTPS(m.TokensPerSec)).FontFeatures("tnum").
							FontSize(11).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					})
				}
				var parts []string
				if m.OutputTokens > 0 {
					parts = append(parts, s.tr("Output")+" "+formatTokenCount(m.OutputTokens))
				}
				if m.TotalTokens > 0 {
					parts = append(parts, s.tr("Total")+" "+formatTokenCount(m.TotalTokens)+" tok")
				}
				if m.DurationMs > 0 {
					parts = append(parts, fmt.Sprintf("%.1fs", float64(m.DurationMs)/1000.0))
				}
				if len(parts) > 0 {
					ui.Text(c, strings.Join(parts, " · ")).FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine()
				}
				if hitPct, ok := m.CacheHitRate(); ok {
					if len(parts) > 0 {
						ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle).SingleLine()
					}
					hitCol := p.TextSubtle
					if hitPct >= 50 {
						hitCol = p.Success
					}
					hitLbl := fmt.Sprintf("%s %.1f%%", s.tr("Hit"), hitPct)
					if !s.isZH() {
						hitLbl = fmt.Sprintf("%.1f%% cache", hitPct)
					}
					ui.Text(c, hitLbl).FontFeatures("tnum").
						FontSize(11).FontWeight(540).TextColor(hitCol).SingleLine()
				}
				if m.ServiceTier != "" {
					s.speedTierBadge(c, p, domain.ServiceTier(m.ServiceTier))
				}
			})
		} else {
			ui.Text(c, s.tr(e.Title)+"  "+e.Text).FontSize(11.5).Font(p.CodeFont).TextColor(p.TextSubtle)
		}

	case "steer":
		if pm, ok := domain.ParsePeerMessage(e.Text); ok {
			s.peerMessageBubble(c, p, v, e, pm, true, false)
			return
		}
		if domain.IsPeerSteerEntryID(e.ID) {
			fallback := domain.PeerMessageEnvelope{
				SenderTitle: strings.TrimSpace(e.Title),
				Body:        strings.TrimSpace(e.Text),
			}
			s.peerMessageBubble(c, p, v, e, fallback, true, fallback.Body == "")
			return
		}
		steerWrap := ui.Column(c.Key("steer-" + e.ID)).FillWidth().AlignItems(ui.End).Gap(4)
		steerWrap.Children(func() {
			steerBubble := ui.Column(c.Key("steer-bub-"+e.ID)).MaxWidth(580).Padding(9, 14).Radius(18).
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32))
			sentActive, sentProg := v.animateSentSteer(c, steerBubble, e.RunID, e.Text)
			promoteActive, promoteProg := false, float32(1)
			if !sentActive {
				promoteActive, promoteProg = v.animateQueuePromotion(c, steerBubble, e.ID)
			}
			if !c.Preferences().ReduceMotion && !s.prefs.ReduceMotion {
				if promoteActive {
					paintBubbleLaunchSheen(steerBubble, p, 18, promoteProg, true)
				} else if sentActive {
					paintBubbleLaunchSheen(steerBubble, p, 18, sentProg, false)
				}
			}
			steerBubble.Children(func() {
				s.messageDelegationBadges(c, p, e.ID, e.Delegations)
				if len(e.Skills) > 0 {
					s.messageSkillBadges(c, p, e.ID, e.Skills)
				}
				if len(e.Attachments) > 0 {
					s.messageAttachmentGrid(c, p, e.ID, e.Attachments)
				}
				steerTxt := strings.TrimSpace(e.Text)
				steerKey := e.ID + "/steer-txt"
				steerWrap := ui.Column(c.Key(steerKey + "-wrap"))
				var steerEl ui.Element
				steerWrap.Children(func() {
					steerEl = ui.Text(c.Key(steerKey), steerTxt).FontSize(13.5).LineHeight(1.5).TextColor(p.Text).Selectable()
					s.renderMessageAnnotationPins(c, p, t.ID, steerKey, steerWrap)
				})
				s.attachSelectableTextMenu(c, p, steerEl, t.ID, steerKey, steerTxt)
			})
			steerMeta := ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(0, 4)
			if sentActive && sentProg < 0.78 {
				steerMeta.Opacity(0)
			}
			steerMeta.Children(func() {
				ui.Icon(c, kubai.CornerDownRight()).FontSize(12).TextColor(p.Accent).Shrink(0)
				ui.Text(c, s.tr("Steering message")).FontSize(11.5).FontWeight(540).TextColor(p.Accent).SingleLine()
				if e.Status != "" {
					stCol := p.TextSubtle
					switch e.Status {
					case "acknowledged":
						stCol = p.Success
					case "dispatching":
						stCol = p.Accent
					case "declined", "not_delivered", "unknown":
						stCol = p.Warning
					}
					ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle)
					ui.Text(c, s.tr(e.Status)).FontSize(11.5).TextColor(stCol).SingleLine()
				}
			})
		})

	case "handoff":
		fromRT, toRT, ok := strings.Cut(strings.TrimSpace(e.Title), "->")
		if !ok {
			fromRT, toRT = "", strings.TrimSpace(e.Title)
		}
		note := s.tr("Switched agent · session context carried over")
		if e.Status == "pending" {
			note = s.tr("Switched agent · next message carries session context")
		}
		s.centeredEventDivider(c, p, "handoff-"+e.ID, func() {
			if fromRT != "" {
				runtimeLogo(c, fromRT, 12)
				ui.Text(c, runtimeName(fromRT)).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Shrink(0)
				ui.Icon(c, kubai.ArrowRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
			}
			if toRT != "" {
				runtimeLogo(c, toRT, 12)
				ui.Text(c, runtimeName(toRT)).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
			}
			dividerDot(c, p)
			ui.Text(c, note).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
		})

	case "task":
		s.taskTimelineCard(c, p, t, e)

	case "plan":
		s.planCard(c, p, t, v, e, isRunActive)

	case "event", "diagnostic":
		s.runtimeEventEntry(c, p, v, e, isRunActive)

	default:
		s.toolItem(c, p, v, e)
	}
}

func resultDisplayWidth(s string) int {
	cols := 0
	for _, r := range s {
		if r > 0x7f {
			cols += 2
		} else {
			cols++
		}
	}
	return cols
}

func (s *desktop) resultNotice(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry) {
	state := domain.State(e.Status)
	title := s.state(state)
	detail := strings.TrimSpace(s.tr(strings.TrimSpace(e.Text)))
	detail = strings.TrimRight(detail, "。.")

	iconSVG := kubai.Info()
	accent := p.TextMuted
	switch state {
	case domain.Failed:
		iconSVG = kubai.CircleAlert()
		accent = p.Danger
	case domain.Interrupted, domain.NeedsReconcile:
		iconSVG = kubai.CircleStop()
		accent = p.Warning
	case domain.Cancelled:
		iconSVG = kubai.CircleSlash()
		accent = p.TextMuted
	case domain.Completed:
		iconSVG = kubai.CircleCheck()
		accent = p.Success
	}

	titleCol := p.Text
	if state == domain.Failed {
		titleCol = p.Danger
	}

	if state == domain.Failed {
		// Flat borderless red left-rail failure trace (no card box): error detail + Continue + Retry + Copy diagnostics.
		zh := s.isZH()
		contLbl := s.tr("Continue")
		if zh {
			contLbl = "继续"
		}
		ui.Box(c.Key("failed-card-"+e.ID)).FillWidth().Padding(4, 0, 6, 4).Children(func() {
			ui.Column(c).FillWidth().Padding(2, 0, 4, 14).Gap(6).
				BorderWidth(0, 0, 0, 2).BorderColor(p.FailAccent.Alpha(0.80)).Children(func() {
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
						ui.Icon(c, kubai.CircleAlert()).Size(14, 14).FontSize(14).TextColor(p.FailAccent).Shrink(0)
					})
					ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
						ui.Text(c, orbAgentDisplayName(t.Runtime)+" · "+orbPhaseStatusText(phaseError, zh)).
							FontSize(12.5).FontWeight(620).TextColor(p.FailAccent).SingleLine()
						ui.Text(c, s.tr("Runtime error")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
					})
					contBtn := ui.ButtonBase(c.Key("failed-continue-"+e.ID)).Label(contLbl).
						Height(22).Padding(0, 8).Gap(5).Radius(5).AlignItems(ui.Center).Shrink(0).
						Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).
						Cursor(ui.CursorPointer).Disabled(!s.connected).Transition(p.Transition)
					if contBtn.Hovered() {
						contBtn.Background(p.Accent.Alpha(0.18)).BorderColor(p.Accent.Alpha(0.45))
					}
					contBtn.Children(func() {
						ui.Icon(c, kubai.CornerDownRight()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.Accent).Shrink(0)
						ui.Text(c, contLbl).FontSize(11.5).FontWeight(600).TextColor(p.Accent).SingleLine()
					}).OnClick(func() {
						v.draft = contLbl
						s.send(t.ID)
					})
					if r, ok := s.run(e.RunID); ok && strings.TrimSpace(r.Input) != "" {
						retryInput := r.Input
						retryBtn := ui.ButtonBase(c.Key("failed-retry-"+e.ID)).Label(s.tr("Retry")).
							Height(22).Padding(0, 7).Gap(5).Radius(5).AlignItems(ui.Center).Shrink(0).
							Cursor(ui.CursorPointer).Disabled(!s.connected).Transition(p.Transition)
						if retryBtn.Hovered() {
							retryBtn.Background(p.SurfaceHover)
						}
						retryBtn.Children(func() {
							ui.Icon(c, kubai.RotateCw()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.Text).Shrink(0)
							ui.Text(c, s.tr("Retry")).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine()
						}).OnClick(func() {
							v.draft = retryInput
							s.send(t.ID)
						})
					}
					if detail != "" {
						diagPayload := fmt.Sprintf("runtime=%s run=%s\n%s", t.Runtime, e.RunID, detail)
						ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Text(c, s.tr("Copy diagnostics")).FontSize(11).TextColor(p.TextMuted).SingleLine()
							action.CopyButton(c.Key("failed-copy-"+e.ID), diagPayload, action.CopyButtonProps{Size: ltheme.Small})
						})
					}
				})
				if detail != "" {
					ui.Scroll(c.Key("failed-scroll-"+e.ID)).MaxHeight(130).FillWidth().Padding(2, scrollbarCompactGutter, 2, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
						ui.Text(c, detail).Font(p.CodeFont).FontSize(11.5).LineHeight(1.5).TextColor(p.FailAccent).Selectable()
					})
				}
			})
		})
		return
	}

	if state == domain.Interrupted && p.Nebula {
		// Flat borderless interrupted trace row (no pill card).
		ui.Row(c.Key("interrupted-card-"+e.ID)).FillWidth().Height(30).Padding(0, 4).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
				ui.Icon(c, kubai.CirclePause()).Size(14, 14).FontSize(14).TextColor(p.TextMuted).Shrink(0)
			})
			ui.Text(c, orbAgentDisplayName(t.Runtime)+" · "+orbPhaseStatusText(phaseInterrupted, s.isZH())).
				FontSize(12.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
			if detail != "" && detail != title {
				ui.Text(c, "· "+detail).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(320)
			}
		})
		return
	}

	isMultiLine := strings.Contains(detail, "\n") || resultDisplayWidth(detail) > 76
	if !isMultiLine {
		s.centeredEventDivider(c, p, "result-"+e.ID, func() {
			ui.Icon(c, iconSVG).FontSize(12).TextColor(accent).Shrink(0)
			ui.Text(c, title).FontSize(11.5).FontWeight(580).TextColor(titleCol).SingleLine().Shrink(0)
			if detail != "" && detail != title {
				dividerDot(c, p)
				ui.Text(c, detail).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			}
		})
		return
	}

	s.expandableCenteredEventDivider(c, p, v, "result:"+e.ID, iconSVG, accent, false, title, titleCol, detail)
}

func (s *desktop) resolvePeerSender(pm domain.PeerMessageEnvelope, fallbackTitle string) (title, runtimeID string, target domain.Thread, hasThread bool) {
	if pm.SenderThreadID != "" {
		if th, ok := s.thread(pm.SenderThreadID); ok {
			target = th
			hasThread = true
			title = strings.TrimSpace(th.Title)
			runtimeID = strings.TrimSpace(th.Runtime)
		}
	}
	if title == "" {
		title = strings.TrimSpace(pm.SenderTitle)
	}
	if title == "" {
		title = strings.TrimSpace(fallbackTitle)
	}
	if title == "" {
		if pm.SenderThreadID != "" {
			title = pm.SenderThreadID
			if len(title) > 10 {
				title = title[:10] + "…"
			}
		} else {
			title = s.tr("Unknown session")
		}
	}
	if runtimeID == "" {
		runtimeID = strings.TrimSpace(pm.SenderRuntime)
	}
	return title, runtimeID, target, hasThread
}

// peerMessageBubble renders a cross-session collaboration message on the user-bubble side
// with a fixed structured header strip and distinct blue-slate card chrome so it is
// immediately distinguishable from human-authored messages and attributes the sending session.
func (s *desktop) peerMessageBubble(
	c *ui.Context, p palette, v *sessionView,
	e domain.Entry, pm domain.PeerMessageEnvelope,
	isSteer, legacyEmpty bool,
) {
	_ = v
	senderTitle, senderRT, targetThread, hasThread := s.resolvePeerSender(pm, e.Title)
	body := strings.TrimSpace(pm.Body)

	peerAccent := p.Info
	peerBg := p.SurfaceRaised.Mix(peerAccent, 0.055)
	peerHeaderBg := p.SurfaceRaised.Mix(peerAccent, 0.11)
	peerBorder := peerAccent.Alpha(0.32)
	peerDivider := peerAccent.Alpha(0.16)
	peerBadgeBg := peerAccent.Alpha(0.12)
	if p.Dark {
		peerBg = p.SurfaceRaised.Mix(peerAccent, 0.085)
		peerHeaderBg = p.SurfaceRaised.Mix(peerAccent, 0.15)
		peerBorder = peerAccent.Alpha(0.36)
		peerDivider = peerAccent.Alpha(0.20)
		peerBadgeBg = peerAccent.Alpha(0.18)
	}

	wrapKey := "peer-msg-" + e.ID
	if isSteer {
		wrapKey = "peer-steer-" + e.ID
	}
	ui.Column(c.Key(wrapKey)).FillWidth().AlignItems(ui.End).Children(func() {
		bubbleWrap := ui.Column(c.Key(wrapKey + "/wrap")).AlignItems(ui.End).MaxWidth(580).Gap(4)
		bubbleWrap.Children(func() {
			bubble := ui.Column(c.Key(wrapKey+"/bub")).MinWidth(240).MaxWidth(580).
				Radius(14, 14, 4, 14).Clip().
				Background(peerBg).Border(1, peerBorder)
			if !p.Dark {
				bubble.Shadow(0, 2, 10, 0, peerAccent.Alpha(0.08))
			}
			bubble.Children(func() {
				// 1. Fixed structured header strip: [Peer session badge] · From · [Agent logo + Sender session title]
				ui.Row(c.Key(wrapKey+"/hdr")).FillWidth().Padding(7, 12).Gap(7).AlignItems(ui.Center).
					Background(peerHeaderBg).Children(func() {
					ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(peerBadgeBg).Children(func() {
						ui.Icon(c, kubai.Link2()).Size(11, 11).FontSize(11).TextColor(peerAccent).Shrink(0)
						ui.Text(c, s.tr("Peer session")).FontSize(10.5).FontWeight(600).TextColor(peerAccent).SingleLine()
					})
					ui.Text(c, s.tr("From")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)

					if hasThread {
						senderBtn := ui.ButtonBase(c.Key(wrapKey+"/sender")).Label(senderTitle).
							Height(22).Padding(0, 6).Gap(5).Radius(6).AlignItems(ui.Center).MinWidth(0).
							Cursor(ui.CursorPointer).Transition(p.Transition)
						if senderBtn.Hovered() {
							senderBtn.Background(peerAccent.Alpha(0.14))
						}
						senderBtn.Children(func() {
							if senderRT != "" {
								runtimeLogo(c, senderRT, 12)
							}
							ui.Text(c, senderTitle).FontSize(12).FontWeight(600).TextColor(p.Text).
								SingleLine().Ellipsis("…").MaxWidth(310)
							ui.Icon(c, kubai.ArrowRight()).Size(11, 11).FontSize(11).TextColor(peerAccent.Alpha(0.82)).Shrink(0)
						}).OnClick(func() {
							s.selectThread(targetThread)
						})
						tip := s.tr("Open source session") + " · " + senderTitle
						if senderRT != "" {
							tip += " (" + runtimeName(senderRT) + ")"
						}
						overlay.Tooltip(c, senderBtn, tip, overlay.TooltipProps{})
					} else {
						ui.Row(c).Height(22).Padding(0, 4).Gap(5).AlignItems(ui.Center).MinWidth(0).Children(func() {
							if senderRT != "" {
								runtimeLogo(c, senderRT, 12)
							}
							ui.Text(c, senderTitle).FontSize(12).FontWeight(600).TextColor(p.Text).
								SingleLine().Ellipsis("…").MaxWidth(320)
						})
					}
				})

				// Hairline divider separating fixed header from message body
				ui.Box(c).FillWidth().Height(1).Background(peerDivider)

				// 2. Fixed body area
				ui.Column(c.Key(wrapKey+"/body")).FillWidth().Padding(9, 13, 10, 13).Gap(6).Children(func() {
					if body != "" {
						peerKey := wrapKey + "/peer-txt"
						peerWrap := ui.Column(c.Key(peerKey + "-wrap")).FillWidth()
						var peerEl ui.Element
						peerWrap.Children(func() {
							peerEl = ui.Text(c.Key(peerKey), body).FontSize(p.ChatFontSize).LineHeight(1.56).TextColor(p.Text).Selectable()
							s.renderMessageAnnotationPins(c, p, "", peerKey, peerWrap)
						})
						s.attachSelectableTextMenu(c, p, peerEl, "", peerKey, body)
					} else if legacyEmpty {
						ui.Text(c, s.tr("Earlier peer message (content not recorded)")).
							FontSize(12.5).LineHeight(1.45).TextColor(p.TextSubtle)
					}
				})
			})

			// 3. Fixed meta footer row below bubble
			showCopy := body != "" && (bubbleWrap.Hovered() || bubbleWrap.FocusWithin())
			copyTarget := float32(0)
			if showCopy {
				copyTarget = 1
			}
			copyOp := bubbleWrap.Animate("peer-copy-op", copyTarget, 140*time.Millisecond)

			ui.Row(c.Key(wrapKey+"/meta")).AlignItems(ui.Center).Gap(6).Padding(0, 4).Children(func() {
				if body != "" {
					copyBox := ui.Row(c).AlignItems(ui.Center).Shrink(0).Opacity(copyOp)
					if !showCopy {
						copyBox.PassThrough()
					}
					copyBox.Children(func() {
						action.CopyButton(c.Key(e.ID+"/copy-peer"), body, action.CopyButtonProps{Size: ltheme.Small})
					})
				}
				ui.Icon(c, kubai.CornerDownRight()).FontSize(12).TextColor(peerAccent).Shrink(0)
				if isSteer {
					ui.Text(c, s.tr("Peer steering")).FontSize(11.5).FontWeight(540).TextColor(peerAccent).SingleLine()
					if e.Status != "" {
						stCol := p.TextSubtle
						switch e.Status {
						case "acknowledged":
							stCol = p.Success
						case "dispatching":
							stCol = peerAccent
						case "declined", "not_delivered", "unknown":
							stCol = p.Warning
						}
						ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle)
						ui.Text(c, s.tr(e.Status)).FontSize(11.5).TextColor(stCol).SingleLine()
					}
				} else {
					ui.Text(c, s.tr("Peer wake")).FontSize(11.5).FontWeight(540).TextColor(peerAccent).SingleLine()
					if r, ok := s.run(e.RunID); ok && r.State == domain.Queued {
						display.Tag(c, s.tr("Queued"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
						lobeBtn(c, p, e.ID+"/remove", s.tr("Withdraw"), btnOpts{
							Variant: action.Text,
							Size:    ltheme.Small,
							Danger:  true,
						}).OnClick(func() { s.changeRun("run.cancel", e.RunID) })
					}
				}
			})
		})
	})
}
