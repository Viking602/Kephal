package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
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
func (s *desktop) thoughtCountChip(p palette, runtimeID, key string, n int) {
	_ = runtimeID
	lbl := s.tr("Thought")
	if n > 1 {
		if s.isZH() {
			lbl = fmt.Sprintf("思考 %d 次", n)
		} else {
			lbl = fmt.Sprintf("%d thoughts", n)
		}
	}
	ui.Row().Key(key).Style(style.Height(20), style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.Text("·").Style(style.FontSize(12), style.TextColor(p.TextSubtle.Alpha(0.60)), style.SingleLine(true), style.NoShrink(true))

		ui.Icon(kubai.Brain()).Style(style.Width(12), style.Height(12)).Style(style.FontSize(12), style.TextColor(p.IconMuted), style.NoShrink(true))

		ui.Text(lbl).Style(style.FontSize(12), style.FontWeight(500), style.FontFeatures("tnum"), style.TextColor(p.TextMuted), style.SingleLine(true))
	})
}

func (s *desktop) liveStatusRow(p palette, t domain.Thread, v *sessionView, row timelineRow) {
	rx := s.rxInit()
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	active := run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling

	if run.State == domain.NeedsReconcile && p.Nebula {
		// Spec 5.6, 04-workbench-needs-confirm: Full-width Accent2 45% card with unknown outcome badge & actions.
		ui.Column().Key(row.key).Style(style.Width(style.Fill), style.Padding(14, 16), style.Radius(14), style.Gap(10), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.Accent2.Alpha(0.45))).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.CircleHelp()).Style(style.FontSize(16), style.TextColor(p.Accent2), style.NoShrink(true))

				ui.Text(s.tr("Needs reconciliation")+" · "+s.tr("Stopped when the application closed.")).
					Style(style.FontSize(13), style.FontWeight(640), style.TextColor(p.Text), style.Grow(1), style.MinWidth(0))
				nebulaStatusPill(s.tr("Outcome unknown"), p.Accent2)
			})
			if detail := strings.TrimSpace(run.Detail); detail != "" {
				ui.Text(detail).Style(style.FontSize(12.5), style.LineHeight(1.5), style.TextColor(p.TextMuted)).Selectable()
			}
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
				nebulaGradientButton(s.pal, "ack-reconcile", s.tr("I checked the worktree, resume queue."), kubai.Check(), 30, false, func() {
					s.changeRun("run.reconcile", run.ID)
				})
				nebulaSecondaryButton(s.pal, "reconcile-term-"+run.ID, s.tr("Open terminal"), kubai.Terminal(), 30, false, func() {
					s.setShowWorkspace(true)
					s.openWorkspacePage(wsPageTerminal)
				})
				ui.Spacer()

				skipBtn := ui.ButtonBase().Key("reconcile-skip-"+run.ID).Label(s.tr("Skip unconfirmed turn")).
					Style(style.Height(28), style.Padding(0, 10), style.Gap(5), style.Radius(7), style.Align(style.Center), style.Cursor(style.CursorPointer)).Style(p.TransitionAttr)

				skipBtn.Style(style.Hover(style.Background(p.SurfaceHover)))
				skipBtn.Children(func() {
					ui.Icon(kubai.SkipForward()).Style(style.FontSize(12.5), style.TextColor(p.TextMuted), style.NoShrink(true))

					ui.Text(s.tr("Skip unconfirmed turn")).Style(style.FontSize(12), style.TextColor(p.TextMuted), style.SingleLine(true))
				}).OnClick(func() {
					s.changeRun("run.reconcile", run.ID)
				})
			})
		})
		return
	}

	ui.Row().Key(row.key).Style(style.Width(style.Fill), style.Height(28), style.Gap(8), style.Align(style.Center), style.Padding(0, 2)).Children(func() {
		_, subs := s.collectSubagentsForRun(v, run.ID, t.Runtime)
		zh := s.isZH()
		agentTitle := runtimeName(t.Runtime)

		if active {
			// V1 Breathing Trace top agent identity row: lightweight brand mark + agent name +
			// optional subagent panel toggle; the sole live orb, status text, timer, and [Esc] 中断
			// live in v1NowLine at the bottom of the active turn (SPEC §5.1, §5.5).
			ui.Row().Key(row.key+"/live-hdr").Style(style.Height(26), style.Gap(7), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				ui.Box().Style(style.Width(20), style.Height(20)).Style(style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Background(p.SurfaceRaised), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
					runtimeLogo(t.Runtime, 12.5)
				})

				ui.Text(agentTitle).Style(style.FontSize(12.5), style.FontWeight(620), style.TextColor(p.Text), style.SingleLine(true))

				if len(subs) > 0 {
					ui.Box().Style(style.Width(1), style.Height(13), style.Background(p.Border), style.NoShrink(true))
					subBtn := ui.ButtonBase().Key(row.key+"/subs-toggle").Label(s.tr("Toggle subagents panel")).
						Style(style.Height(22), style.Padding(0, 7, 0, 5), style.Gap(5), style.Radius(7), style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer)).Style(p.TransitionAttr)

					subBtn.Style(style.Hover(style.Background(p.SurfaceHover)),
						style.When(rx.subagentPanelOpen, style.Background(p.Primary.Alpha(0.14))))
					subBtn.Children(func() {
						stackedSubagentLogos(p, row.key+"/subs-logos", subs, 15, 3)
						subTxt := fmt.Sprintf("%d %s", len(subs), s.tr("subagents"))
						if !zh && len(subs) == 1 {
							subTxt = "1 subagent"
						}

						ui.Text(subTxt).Style(style.FontSize(11), style.FontWeight(580), style.FontFeatures("tnum"), style.TextColor(p.TextMuted), style.SingleLine(true))
					}).OnClick(func() {
						s.setSubagentPanelOpen(!rx.subagentPanelOpen.Peek())
					})
					overlay.Tooltip(subBtn, s.tr("Toggle subagents panel"), overlay.TooltipProps{})
				}
			})
		} else {
			avatar := ui.Box().Style(style.Width(22), style.Height(22)).Style(style.Radius(7), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Background(p.SurfaceRaised), style.BorderWidth(1), style.BorderColor(p.Border))
			avatar.Children(func() {
				runtimeLogoTinted(t.Runtime, 13.5, p.Text)
			})

			ui.Icon(kubai.TriangleAlert()).Style(style.Width(13.5), style.Height(13.5)).Style(style.FontSize(13.5), style.TextColor(p.Warning), style.NoShrink(true))

			ui.Text(agentTitle+" · "+s.state(run.State)).Style(style.FontSize(12.5), style.FontWeight(540), style.TextColor(p.TextMuted), style.SingleLine(true))
		}
		s.turnHooks(v, row.key, row.hooks, active)
		s.turnWarnings(p, row.key, row.warnings)

		if active {
			hairline := p.BorderSubtle
			if p.Dark {
				hairline = p.Border.Alpha(0.68)
			}

			ui.Box().Style(style.Grow(1), style.MinWidth(16), style.Height(1), style.Background(hairline))
		} else {
			ui.Spacer()
		}

		s.liveUsagePill(v, run.ID)

		if run.State == domain.NeedsReconcile {
			lobeBtn(p, "ack-reconcile", s.tr("Acknowledge unknown result"), btnOpts{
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

func (s *desktop) liveUsagePill(v *sessionView, runID string) {
	c := ui.Current()
	vrx := v.rxInit()
	revision := ui.NewMemo(func() uint64 {
		_ = vrx.historyRev.Get()
		return v.usageRevision
	})
	usage := ui.NewMemo(func() domain.UsageMetrics {
		_ = revision.Get()
		m, _ := usageForRun(v.history, runID)
		return m
	})
	ui.Show(func() bool {
		m := usage.Get()
		return m.TokensPerSec > 0 || m.OutputTokens > 0
	}, func() {
		st := ui.Row().Key("live-speed-"+runID).Style(
			style.Height(24), style.Padding(0, 8), style.Gap(6), style.Radius(7), style.Align(style.Center), style.NoShrink(true),
			style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
			}),
		)
		spring := ui.Animation{Spring: ui.SpringOptions{Duration: 220 * time.Millisecond, Bounce: 0.04, Precision: 0.1}}
		tps := ui.NewAnimated(float32(usage.Peek().TokensPerSec), spring)
		output := ui.NewAnimated(float32(usage.Peek().OutputTokens), spring)
		ui.Watch(usage.Get, func(m, _ domain.UsageMetrics) {
			if s.snapTimelineStream(v, c.Now()) || v.timelineScrolling(c.Now()) || s.reduceMotionPeek() {
				tps.Jump(float32(m.TokensPerSec))
				output.Jump(float32(m.OutputTokens))
			} else {
				tps.Set(float32(m.TokensPerSec))
				output.Set(float32(m.OutputTokens))
			}
		})
		st.Children(func() {
			ui.Box().Style(style.Width(5.5), style.Height(5.5), style.Radius(3),
				style.Background(s.palColor(func(p palette) style.Color { return p.Success })), style.NoShrink(true))
			font := style.Font(func() string { return s.pal().CodeFont })
			ui.Show(func() bool { return usage.Get().TokensPerSec > 0 }, func() {
				ui.Text(func() string { return formatSpeedTPS(float64(max(0, tps.Get()))) }).Style(font,
					style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(580),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
			})
			ui.Show(func() bool { return usage.Get().OutputTokens > 0 }, func() {
				fg := style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle }))
				ui.Show(func() bool { return usage.Get().TokensPerSec > 0 }, func() {
					ui.Text("·").Style(style.FontSize(10.5), fg, style.SingleLine(true))
				})
				ui.Text(func() string { return formatTokenCount(int64(max(0, output.Get())+0.5)) + " tok" }).
					Style(font, style.FontFeatures("tnum"), style.FontSize(10.5), fg, style.SingleLine(true))
			})
			ui.DynamicOn(func() domain.ServiceTier {
				return domain.EffectiveServiceTier(domain.ServiceTier(usage.Get().ServiceTier), domain.TierStandard)
			}, func(tier domain.ServiceTier) {
				if tier != domain.TierStandard {
					ui.Dynamic(func() {
						p := s.pal()
						_ = s.rxInit().language.Get()
						ui.Box().Style(style.Width(1), style.Height(10), style.Background(p.Border), style.NoShrink(true))
						s.speedTierBadge(p, tier)
					})
				}
			})
		})
		overlay.Tooltip(st, func() string {
			_ = s.rxInit().language.Get()
			return s.formatUsageTooltip(usage.Get())
		}, overlay.TooltipProps{})
	})
}

func (s *desktop) turnWarnings(_ palette, key string, messages []string) {
	if len(messages) == 0 {
		return
	}
	c := ui.Current()
	open := ui.NewSignal(false)
	var overIcon, overPanel, pinned, dismissed bool
	var closeTimer func()
	cancelClose := func() {
		if closeTimer != nil {
			closeTimer()
			closeTimer = nil
		}
	}
	ui.OnCleanup(cancelClose)
	delayClose := func() {
		cancelClose()
		if open.Peek() && !overIcon && !overPanel && !pinned {
			closeTimer = c.After(180*time.Millisecond, func() {
				closeTimer = nil
				open.Set(false)
			})
		}
	}
	ui.Watch(open.Get, func(on, _ bool) {
		if !on {
			cancelClose()
			overPanel, pinned, dismissed = false, false, overIcon
		}
	})
	icon := ui.ButtonBase().Key(key+"/warnings").Label(s.trSig("Warning")).Style(
		style.Width(22), style.Height(19), style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		s.palStyle(func(p palette) style.Attr {
			highlight := style.Of(style.Background(p.Warning.Alpha(0.12)), style.TextColor(p.Warning))
			return style.Of(style.TextColor(p.Warning.Alpha(0.84)), style.Hover(highlight), style.FocusVisible(highlight), style.When(open, highlight))
		}),
	).OnHover(func(in bool) {
		overIcon = in
		if in {
			cancelClose()
			if !dismissed {
				open.Set(true)
			}
		} else {
			dismissed = false
			delayClose()
		}
	}).OnClick(func() {
		pinned = !pinned
		open.Set(pinned)
	})
	icon.Children(func() { ui.Icon(kubai.TriangleAlert()).Style(style.FontSize(12.5)) })
	ui.PopoverBase(icon, open, func(panel ui.Element) {
		panel.Key(key+"/warning-popover").Style(
			style.Width(func() float32 { return min(400, max(0, c.Size().Get().Width-20)) }),
			style.Padding(5), style.Radius(12), style.Overflow(style.Clip), style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.BorderColor(liquidGlassBorder(p)), style.Shadow(style.BoxShadow{Y: 12, Blur: 30, Color: liquidGlassShadow(p)}), s.upwardPopupTransition())
			}),
		).MaterialFunc(func() ui.Material { return liquidPopoverMaterial(s.pal(), false) }).OnHover(func(in bool) {
			overPanel = in
			delayClose()
		})
		panel.Children(func() {
			ui.ScrollView().Key(key+"/warning-list").Label(s.trSig("Warnings in this turn")).Style(
				style.MaxHeight(func() float32 { return min(280, max(0, c.Size().Get().Height-48)) }),
				style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0),
			).ScrollbarInsets(style.Pad(2, 0, 2, 0)).KeepScrollbars(true).Children(func() {
				ui.Column().Style(style.Width(style.Fill)).Children(func() {
					for i, message := range messages {
						if i > 0 {
							ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
						}
						ui.Text(message).Style(style.Width(style.Fill), style.Padding(7, 8), style.FontSize(12), style.LineHeight(1.4),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text }))).Selectable()
					}
				})
			})
		})
	}, ui.Placement{Side: ui.SideTop, Offset: 5})
}

func (s *desktop) foldedPreambleEntry(t domain.Thread, e domain.Entry) {
	body := strings.TrimSpace(e.Text)
	if body == "" {
		return
	}
	ui.Column().Key("folded-asst-"+e.ID).Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(4, 2)).Children(func() {
		s.chatMarkdown(t, e.ID+"/folded-md", body, lmarkdown.MarkdownProps{
			Variant:    lmarkdown.Chat,
			FontSize:   13,
			LineHeight: 1.5,
		})
	})
}

func (s *desktop) queuedStack(thread func() domain.Thread, v *sessionView, queued func() []domain.Run) {
	id := ui.Untrack(thread).ID
	vrx := v.rxInit()
	expanded := func() bool { return !vrx.queueCollapsed.Get() || len(queued()) == 1 }
	collapsed := func() bool { return !expanded() }
	type queueItem struct {
		run       domain.Run
		timestamp string
	}
	stack := ui.Column().Key("queue-stack-col-"+id).Style(style.Width(style.Fill), style.Align(style.End), style.Gap(10))
	stack.Children(func() {
		s.animatedDisclosure("queue-summary-"+id, collapsed, s.reduceMotion, func() {
			ui.Dynamic(func() {
				runs := queued()
				if len(runs) > 0 {
					_ = s.rxInit().language.Get()
					s.queuedSummary(s.pal(), v, runs)
				}
			})
		})
		s.animatedDisclosure("queue-items-"+id, expanded, s.reduceMotion, func() {
			ui.Column().Style(style.Width(style.Fill), style.Align(style.End), style.Gap(10)).Children(func() {
				ui.For(func() []queueItem {
					runs := queued()
					rows := make([]queueItem, 0, len(runs))
					prevMinute := ""
					for _, run := range runs {
						text := ""
						if !run.CreatedAt.IsZero() {
							minute := run.CreatedAt.Local().Format("15:04")
							if minute != prevMinute {
								text = minute
							}
							prevMinute = minute
						}
						rows = append(rows, queueItem{run, text})
					}
					return rows
				}, func(item queueItem) string { return item.run.ID }, func(item queueItem) {
					ui.Dynamic(func() {
						p, t := s.pal(), thread()
						_ = s.rxInit().language.Get()
						_ = s.rxInit().runsRev.Get()
						bg, border := queuedBubbleColors(p)
						s.queuedMessageItem(p, t, v, item.run, item.timestamp, bg, border)
					})
				})
			})
		})
		ui.Show(func() bool { return len(queued()) > 1 }, func() {
			label := func() string {
				if collapsed() {
					return s.trSig("Expand")()
				}
				return s.trSig("Collapse")()
			}
			ui.Row().Style(style.Width(style.Fill), style.Justify(style.End), style.Padding(0, 4)).Children(func() {
				ui.DynamicOn(expanded, func(on bool) {
					key := "queue-expand-btn"
					if on {
						key = "queue-collapse-btn"
					}
					btn := ui.ButtonBase().Key(key).Label(label).Expanded(expanded).Style(
						style.Height(22), style.Padding(0, 6), style.Gap(4), style.Radius(6), style.Align(style.Center), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.TextColor(p.TextMuted), style.Hover(style.Background(p.SurfaceHover)), p.TransitionAttr)
						}),
					)
					btn.Children(func() {
						ui.Text(label).Style(style.FontSize(12), style.SingleLine(true))
						ui.Icon(kubai.ChevronDown()).Style(style.FontSize(13), style.NoShrink(true), style.Rotate(180*boolToF32(on)))
					}).OnClick(func() { v.setQueueCollapsed(on) })
				})
			})
		})
	})
}

func queuedBubbleColors(p palette) (bg, border style.Color) {
	if !p.Dark {
		return p.Canvas, style.RGB(0xC6, 0xCA, 0xD2)
	}
	return p.Surface.Alpha(0.45), p.BorderStrong
}

func (s *desktop) queuedSummary(p palette, v *sessionView, queued []domain.Run) {
	bg, border := queuedBubbleColors(p)
	ui.Column().Style(style.Width(style.Fill), style.Align(style.End)).Children(func() {
		summary := ui.ButtonBase().Key("queue-collapsed-summary").Label(s.trSig("Expand")).Style(
			style.MaxWidth(580), style.Padding(9, 14), style.Radius(16), style.Gap(8), style.Align(style.Center),
			style.Background(bg), style.BorderWidth(1), style.BorderColor(border), style.BorderStyle(style.Dashed), style.Cursor(style.CursorPointer),
			style.Hover(style.Background(p.SurfaceHover.Alpha(0.75))), p.TransitionAttr,
		)
		v.animateSentMessage(summary, queued[len(queued)-1].ID)
		summary.Children(func() {
			ui.Icon(kubai.Clock()).Style(style.FontSize(13), style.TextColor(p.TextMuted), style.NoShrink(true))
			ui.Textf("%d %s", len(queued), s.tr("queued messages")).
				Style(style.FontSize(12.5), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true), style.NoShrink(true))
			raw := queued[0].Input
			if pm, ok := domain.ParsePeerMessage(raw); ok {
				sender, _, _, _ := s.resolvePeerSender(pm, "")
				raw = fmt.Sprintf("[%s · %s] %s", s.tr("Peer session"), sender, pm.Body)
			}
			if preview := strings.TrimSpace(strings.ReplaceAll(raw, "\n", " ")); preview != "" {
				ui.Text("·").Style(style.FontSize(12), style.TextColor(p.TextSubtle), style.NoShrink(true))
				ui.Text(preview).Style(style.FontSize(12.5), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(300))
			}
		}).OnClick(func() { v.setQueueCollapsed(false) })
	})
}

// styleUserMessageBubble paints the sculpted Liquid Glass user message bubble across
// all presets (Graphite silver-quartz, FireFly ivory-jade, Nebula lilac-ice) with soft
// ambient lift, crisp specular rim, and directional glass bevel.
func styleUserMessageBubble(bubble ui.Element, p palette) float32 {
	if !p.Nebula {
		bubble.Style(style.Background(p.MessageSurface), style.BorderWidth(1), style.BorderColor(p.MessageBorder))
		return 18
	}
	const rad = radiusShell
	bubble.Style(style.Radius(rad, rad, radiusBadge, rad)).Draw(func(pt *ui.Painter, r ui.Rect) {
		if glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
			pt.Fill(r, p.MessageSurface, rad)
			pt.Border(r, p.MessageBorder, 1, rad)
			return
		}
		switch {
		case p.Mono:
			if p.Dark {
				pt.Shadow(r, rad, 0, 4, 14, 0, style.RGBA(0, 0, 0, 0.30))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 138,
					Stops: []ui.GradientStop{
						{Color: style.RGBA(255, 255, 255, 0.095), At: 0},
						{Color: style.RGBA(255, 255, 255, 0.055), At: 1},
					},
				}, rad)
				pt.Border(r, style.RGBA(255, 255, 255, 0.15), 1, rad)
			} else {
				pt.Shadow(r, rad, 0, 4, 14, 0, style.RGBA(18, 24, 34, 0.075))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 138,
					Stops: []ui.GradientStop{
						{Color: style.RGBA(255, 255, 255, 0.72), At: 0},
						{Color: style.RGBA(236, 241, 244, 0.56), At: 1},
					},
				}, rad)
				pt.Border(r, style.RGBA(255, 255, 255, 0.86), 1, rad)
			}
		case p.Spring:
			if p.Dark {
				pt.Shadow(r, rad, 0, 4, 14, 0, style.RGBA(0, 0, 0, 0.30))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: style.RGBA(46, 152, 140, 0.20), At: 0},
						{Color: style.RGBA(203, 178, 125, 0.12), At: 1},
					},
				}, rad)
				pt.Border(r, style.RGBA(218, 248, 242, 0.19), 1, rad)
			} else {
				pt.Shadow(r, rad, 0, 4, 14, 0, style.RGBA(22, 88, 82, 0.085))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: style.RGBA(244, 254, 250, 0.82), At: 0},
						{Color: style.RGBA(228, 247, 241, 0.68), At: 0.56},
						{Color: style.RGBA(252, 246, 234, 0.64), At: 1},
					},
				}, rad)
				pt.Border(r, style.RGBA(255, 255, 255, 0.88), 1, rad)
			}
		default:
			// Nebula Glass
			if p.Dark {
				pt.Shadow(r, rad, 0, 4, 14, 0, style.RGBA(0, 0, 0, 0.30))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: style.RGBA(139, 92, 246, 0.22), At: 0},
						{Color: style.RGBA(56, 189, 248, 0.13), At: 1},
					},
				}, rad)
				pt.Border(r, style.RGBA(232, 226, 255, 0.19), 1, rad)
			} else {
				pt.Shadow(r, rad, 0, 4, 14, 0, style.RGBA(46, 32, 118, 0.085))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 136,
					Stops: []ui.GradientStop{
						{Color: style.RGBA(248, 246, 255, 0.84), At: 0},
						{Color: style.RGBA(234, 230, 254, 0.68), At: 0.56},
						{Color: style.RGBA(228, 244, 254, 0.62), At: 1},
					},
				}, rad)
				pt.Border(r, style.RGBA(255, 255, 255, 0.88), 1, rad)
			}
		}
		paintLiquidGlassBevel(pt, r, rad, p, false)
	})
	return rad
}

func (s *desktop) queuedMessageItem(
	p palette, t domain.Thread, v *sessionView,
	r domain.Run, timestamp string,
	bubbleBg, dashedBorder style.Color,
) {
	c := ui.Current()
	vrx := v.rxInit()
	item := ui.Column().Key("queued-item-"+r.ID).Style(style.Width(style.Fill), style.Align(style.End), style.Gap(4))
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
	launch := v.sentMessage
	remaining := 500*time.Millisecond - time.Since(launch.acceptedAt)
	seamlessImmediate := ui.NewSignal(r.ID == launch.runID && launch.expectImmediate && !hasActive && remaining > 0)
	if seamlessImmediate.Peek() {
		ui.OnCleanup(c.After(remaining, func() { seamlessImmediate.Set(false) }))
	}
	item.Children(func() {
		ui.Dynamic(func() {
			if seamlessImmediate.Get() {
				txt := strings.TrimSpace(r.Input)
				hasAtts := len(r.Attachments) > 0
				bubble := ui.Column().Key("queued-imm-"+r.ID).Style(style.Gap(8), style.MinWidth(0), style.MaxWidth(580), style.Padding(10, 15), style.Radius(18, 18, 6, 18))
				sentProg := v.animateSentMessage(bubble, r.ID)
				sheenRad := styleUserMessageBubble(bubble, p)
				if hasAtts && txt == "" && len(r.Skills) == 0 && len(r.Delegations) == 0 {
					bubble.Style(style.Padding(6), style.Radius(14))
					sheenRad = 14
				} else if hasAtts {
					bubble.Style(style.Padding(7, 7, 10, 7), style.Radius(16, 16, 6, 16))
					sheenRad = 14
				}
				s.paintBubbleLaunchSheen(bubble, sheenRad, sentProg, false)
				bubble.Children(func() {
					s.messageDelegationBadges(p, "q-"+r.ID, r.Delegations)
					if len(r.Skills) > 0 {
						s.messageSkillBadges(p, "q-"+r.ID, r.Skills)
					}
					if hasAtts {
						s.messageAttachmentGrid(p, "q-"+r.ID, r.Attachments)
					}
					if txt != "" {
						qTxtKey := r.ID + "/q-txt"
						txtWrap := ui.Column().Key(qTxtKey + "-wrap").Selectable()
						if hasAtts {
							txtWrap.Style(style.Padding(0, 6))
						}
						txtWrap.Children(func() {
							ui.Text(txt).Key(qTxtKey).Style(style.FontSize(p.ChatFontSize), style.LineHeight(1.56), style.TextColor(p.Text))
							s.renderMessageAnnotationPins(p, t.ID, qTxtKey, txtWrap)
						})
						s.attachSelectionContextMenu(txtWrap, t.ID, qTxtKey, func() string { return txt })
					}
				})
				// Match user-msg copy-row height (24px - 6px margin) so handoff to input entry has 0px shift.
				ui.Box().Style(style.Height(18))
				return
			}

			if vrx.editingQueueID.Get() == r.ID {
				qHasEditPayload := len(r.Delegations) > 0 || len(r.Attachments) > 0 || len(r.Skills) > 0

				card := ui.Column().Key("queued-edit-card-"+r.ID).Style(style.Width(style.Fill), style.MaxWidth(580), style.Padding(10, 12, 8, 12), style.Radius(16), style.Gap(8), style.Background(p.SurfaceRaised), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.75)), style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 14, Spread: 0, Color: p.Shadow}))
				card.Children(func() {
					s.messageDelegationBadges(p, "queued-edit-"+r.ID, r.Delegations)

					draft := vrx.editingQueueDraft
					editor := glassTextArea(s.pal, draft).Lines(2, 6).
						OnChange(func() { v.setEditingQueue(r.ID, draft.Peek()) }).
						OnTextKey(func(key ui.TextKey) bool {
							if key.Key == ui.KeyEscape {
								s.cancelEditQueued(v)
								return true
							}
							if key.Key == ui.KeyEnter && key.Mods == ui.Cmd {
								v.setEditingQueue(r.ID, key.Text())
								s.saveEditQueued(v)
								return true
							}
							return false
						})
					input := editor.FocusRing(false).Style(style.Width(style.Fill), style.Padding(2), style.FontSize(13.5), style.LineHeight(1.5), style.TextColor(p.Text)).
						Label(s.trSig("Edit"))
					ui.OnCleanup(c.After(0, func() { input.Focus(ui.FocusOptions{PreventScroll: true}) }))
					ui.Row().Style(style.Width(style.Fill), style.Justify(style.End), style.Gap(6), style.Align(style.Center)).Children(func() {
						lobeBtn(p, "queued-edit-cancel-"+r.ID, s.tr("Cancel"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
						}).OnClick(func() { s.cancelEditQueued(v) })
						lobeBtn(p, "queued-edit-save-"+r.ID, s.tr("Save"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							DisabledFn: func() bool {
								value := draft.Get()
								return (!qHasEditPayload && strings.TrimSpace(value) == "") || len(value) > app.MaxInput
							},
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
			qBubble := ui.Column().Key("queued-bub-"+r.ID).Style(style.MaxWidth(580), style.Gap(8), style.Padding(9, 14), style.Radius(18), style.Background(bubbleBg), style.BorderWidth(1), style.BorderColor(qBorder), style.BorderStyle(style.Dashed))
			if qIsPeer {
				qBubble.Style(style.Radius(14))
			}
			sentProg := v.animateSentMessage(qBubble, r.ID)
			qRad := float32(18)
			if qIsPeer {
				qRad = 14
			}
			if qHasAtts && qTxt == "" && len(r.Skills) == 0 && len(r.Delegations) == 0 {
				qBubble.Style(style.Padding(6), style.Radius(14))
				qRad = 14
			} else if qHasAtts {
				qBubble.Style(style.Padding(7, 7, 10, 7), style.Radius(16))
				qRad = 16
			}
			s.paintBubbleLaunchSheen(qBubble, qRad, sentProg, false)
			qBubble.Children(func() {
				if qIsPeer {
					senderTitle, senderRT, _, _ := s.resolvePeerSender(qPeer, "")
					ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
						ui.Row().Style(style.Height(19), style.Padding(0, 6), style.Gap(4), style.Radius(999), style.Align(style.Center), style.NoShrink(true), style.Background(p.Info.Alpha(0.14))).Children(func() {
							ui.Icon(kubai.Link2()).Style(style.Width(10.5), style.Height(10.5)).Style(style.FontSize(10.5), style.TextColor(p.Info), style.NoShrink(true))

							ui.Text(s.tr("Peer session")).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(p.Info), style.SingleLine(true))
						})

						ui.Text(s.tr("From")).Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))
						if senderRT != "" {
							runtimeLogo(senderRT, 11.5)
						}

						ui.Text(senderTitle).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(300))
					})

					ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(p.Info.Alpha(0.16)))
					qTxt = strings.TrimSpace(qPeer.Body)
				}
				s.messageDelegationBadges(p, "q-"+r.ID, r.Delegations)
				if len(r.Skills) > 0 {
					s.messageSkillBadges(p, "q-"+r.ID, r.Skills)
				}
				if qHasAtts {
					s.messageAttachmentGrid(p, "q-"+r.ID, r.Attachments)
				}
				if qTxt != "" {
					qpTxtKey := r.ID + "/qp-txt"
					txtWrap := ui.Column().Key(qpTxtKey + "-wrap").Selectable()
					if qHasAtts {
						txtWrap.Style(style.Padding(0, 6))
					}
					txtWrap.Children(func() {
						ui.Text(qTxt).Key(qpTxtKey).Style(style.FontSize(13.5), style.LineHeight(1.5), style.TextColor(p.Text.Alpha(0.88)))
						s.renderMessageAnnotationPins(p, t.ID, qpTxtKey, txtWrap)
					})
					s.attachSelectionContextMenu(txtWrap, t.ID, qpTxtKey, func() string { return qTxt })
				}
			})

			// Subtle right-aligned inline action bar: [HH:MM] [↑ Send now] [✎] [×]
			qActions := ui.Row().Style(style.Align(style.Center), style.Gap(6), style.Padding(0, 4))
			styleLaunchingMeta(qActions, sentProg)

			qActions.Children(func() {
				if timestamp != "" {
					ui.Text(timestamp).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Margin(0, 4, 0, 0))
				}

				sendNow := ui.ButtonBase().Key("queued-send-now-"+r.ID).Label(s.tr("Send now")).
					Style(style.Height(22), style.Padding(0, 6), style.Gap(4), style.Radius(6), style.Align(style.Center), style.Cursor(style.CursorPointer)).Style(p.TransitionAttr)
				sendNow.Style(style.TextColor(p.TextMuted), style.Hover(style.Background(p.SurfaceHover), style.TextColor(p.Text)))
				sendNow.Children(func() {
					ui.Icon(kubai.ArrowUp()).Style(style.FontSize(12), style.NoShrink(true))

					ui.Text(s.tr("Send now")).Style(style.FontSize(12), style.FontWeight(500), style.SingleLine(true))
				}).OnClick(func() { s.promoteQueued(t, r, promotion) })
				overlay.Tooltip(sendNow, sendNowTip, overlay.TooltipProps{})

				editBtn := ui.ButtonBase().Key("queued-edit-"+r.ID).Label(s.tr("Edit")).
					Style(style.Width(22), style.Height(22)).Style(style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer)).Style(p.TransitionAttr)
				editBtn.Style(style.TextColor(p.TextMuted), style.Hover(style.Background(p.SurfaceHover), style.TextColor(p.Text)))
				editBtn.Children(func() {
					ui.Icon(kubai.Pencil()).Style(style.FontSize(12.5))
				}).OnClick(func() { s.startEditQueued(v, r) })
				overlay.Tooltip(editBtn, s.tr("Edit"), overlay.TooltipProps{})

				delBtn := ui.ButtonBase().Key("queued-cancel-"+r.ID).Label(s.tr("Remove from queue")).
					Style(style.Width(22), style.Height(22)).Style(style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer)).Style(p.TransitionAttr)
				delBtn.Style(style.TextColor(p.TextMuted), style.Hover(style.Background(p.DangerSurface), style.TextColor(p.Danger)))
				delBtn.Children(func() {
					ui.Icon(kubai.X()).Style(style.FontSize(13))
				}).OnClick(func() { s.cancelQueued(t, r) })
				overlay.Tooltip(delBtn, s.tr("Remove from queue"), overlay.TooltipProps{})
			})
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

func (s *desktop) entry(p palette, t domain.Thread, v *sessionView, row timelineRow) {
	e := row.entry
	isRunActive := false
	if r, ok := s.run(e.RunID); ok && (r.State == domain.Running || r.State == domain.Dispatching) {
		isRunActive = true
	}

	switch e.Kind {
	case "input":
		if pm, ok := domain.ParsePeerMessage(e.Text); ok {
			s.peerMessageBubble(p, t, v, e, pm, false, false)
			return
		}
		label := s.tr("You")
		if e.Title != "User" && e.Title != "" {
			label = s.tr(e.Title)
		}
		body := strings.TrimSpace(e.Text)
		ui.Column().Key("user-msg-"+e.ID).Style(style.Width(style.Fill), style.Align(style.End), style.Margin(0, 0, -6, 0)).Children(func() {
			// Shrink-wrapped bubble + reserved copy footer row so hovering ONLY the bubble
			// fades in the copy icon smoothly with zero vertical layout shift.
			bubbleWrap := ui.Column().Key("user-wrap-"+e.ID).Style(style.Align(style.End), style.MaxWidth(580), style.Gap(0))
			bubbleWrap.Children(func() {
				bubble := ui.Column().Key("user-bub-"+e.ID).Style(style.Gap(8), style.MinWidth(0), style.MaxWidth(580), style.Padding(10, 15), style.Radius(18, 18, 6, 18))
				sent := v.animateSentMessage(bubble, e.RunID)
				var promoted *ui.Animated
				if sent == nil {
					promoted = v.animateQueuePromotion(bubble, e.RunID)
				}
				sheenRad := styleUserMessageBubble(bubble, p)
				hasAtts := len(e.Attachments) > 0
				hlRadii := [4]float32{sheenRad, sheenRad, sheenRad, sheenRad}
				if body == "" && hasAtts && len(e.Skills) == 0 && len(e.Delegations) == 0 && (e.Title == "" || e.Title == "User") {
					bubble.Style(style.Padding(6), style.Radius(14))
					sheenRad = 14
					hlRadii = [4]float32{14, 14, 14, 14}
				} else if hasAtts {
					bubble.Style(style.Padding(7, 7, 10, 7), style.Radius(16, 16, 6, 16))
					sheenRad = 14
					if !p.Nebula {
						hlRadii = [4]float32{16, 16, 6, 16}
					}
				} else if !p.Nebula {
					hlRadii = [4]float32{18, 18, 6, 18}
				}
				launchProg, fromQueue := sent, false
				if launchProg == nil && promoted != nil {
					launchProg, fromQueue = promoted, true
				}
				s.paintBubbleOverlay(v, bubble, e.ID, sheenRad, hlRadii, launchProg, fromQueue)
				bubble.Children(func() {
					if e.Title != "User" && e.Title != "" {
						display.Tag(label, display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
					}
					s.messageDelegationBadges(p, e.ID, e.Delegations)
					if len(e.Skills) > 0 {
						s.messageSkillBadges(p, e.ID, e.Skills)
					}
					if hasAtts {
						s.messageAttachmentGrid(p, e.ID, e.Attachments)
					}
					if body != "" {
						bodyTxtKey := e.ID + "/body-txt"
						txtWrap := ui.Column().Key(bodyTxtKey + "-wrap").Selectable()
						if hasAtts {
							txtWrap.Style(style.Padding(0, 6))
						}
						txtWrap.Children(func() {
							ui.Text(body).Key(bodyTxtKey).Style(style.FontSize(p.ChatFontSize), style.LineHeight(1.56), style.TextColor(p.Text))
							s.renderMessageAnnotationPins(p, t.ID, bodyTxtKey, txtWrap)
						})
						s.attachSelectionContextMenu(txtWrap, t.ID, bodyTxtKey, func() string { return body })
					}

					if r, ok := s.run(e.RunID); ok && r.State == domain.Queued {
						ui.Row().Style(style.Justify(style.End), style.Gap(6), style.Align(style.Center)).Children(func() {
							display.Tag(s.tr("Queued"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
							lobeBtn(p, e.ID+"/remove", s.tr("Withdraw"), btnOpts{
								Variant: action.Text,
								Size:    ltheme.Small,
								Danger:  true,
							}).OnClick(func() { s.changeRun("run.cancel", e.RunID) })
						})
					}
				})

				if body != "" {
					visible, opacity := chatCopyReveal(bubbleWrap, s.reduceMotion)
					ui.Row().Style(style.Height(24), style.Justify(style.End), style.Align(style.Center), style.Padding(2, 4, 0, 4), ui.LiveOpacity(opacity)).
						IgnoreInput(func() bool { return !visible() }).Children(func() {
						action.CopyButton(body, action.CopyButtonProps{Size: ltheme.Small}).Key(e.ID + "/copy-input")
					})
				} else {
					ui.Box().Style(style.Height(24))
				}
			})
		})

	case "reasoning":
		s.reasoningBlock(p, t, v, reasoningRowEntries(row), isRunActive, true)

	case "assistant":
		s.assistantEntry(func() domain.Thread { return t }, v, func() timelineRow { return row })

	case "result":
		s.resultNotice(p, t, v, e)

	case "usage":
		if m, ok := domain.ParseUsage(e.Text); ok {
			ui.Row().Style(style.Align(style.Center), style.Gap(8), style.Padding(0, 2)).Children(func() {
				if m.TokensPerSec > 0 {
					ui.Row().Style(style.Align(style.Center), style.Gap(4)).Children(func() {
						ui.Icon(kubai.Activity()).Style(style.FontSize(11.5), style.TextColor(p.Success), style.NoShrink(true))

						ui.Text(formatSpeedTPS(m.TokensPerSec)).Style(style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true))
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
					ui.Text(strings.Join(parts, " · ")).Style(style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true))
				}
				if hitPct, ok := m.CacheHitRate(); ok {
					if len(parts) > 0 {
						ui.Text("·").Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true))
					}
					hitCol := p.TextSubtle
					if hitPct >= 50 {
						hitCol = p.Success
					}
					hitLbl := fmt.Sprintf("%s %.1f%%", s.tr("Hit"), hitPct)
					if !s.isZH() {
						hitLbl = fmt.Sprintf("%.1f%% cache", hitPct)
					}

					ui.Text(hitLbl).Style(style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(540), style.TextColor(hitCol), style.SingleLine(true))
				}
				if m.ServiceTier != "" {
					s.speedTierBadge(p, domain.ServiceTier(m.ServiceTier))
				}
			})
		} else {
			ui.Text(s.tr(e.Title)+"  "+e.Text).Style(style.FontSize(11.5), style.Font(p.CodeFont), style.TextColor(p.TextSubtle))
		}

	case "steer":
		if pm, ok := domain.ParsePeerMessage(e.Text); ok {
			s.peerMessageBubble(p, t, v, e, pm, true, false)
			return
		}
		if domain.IsPeerSteerEntryID(e.ID) {
			fallback := domain.PeerMessageEnvelope{
				SenderTitle: strings.TrimSpace(e.Title),
				Body:        strings.TrimSpace(e.Text),
			}
			s.peerMessageBubble(p, t, v, e, fallback, true, fallback.Body == "")
			return
		}
		steerWrap := ui.Column().Key("steer-"+e.ID).Style(style.Width(style.Fill), style.Align(style.End), style.Gap(4))
		steerWrap.Children(func() {
			steerBubble := ui.Column().Key("steer-bub-"+e.ID).Style(style.MaxWidth(580), style.Padding(9, 14), style.Radius(18), style.Background(p.AccentSurface), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.32)))
			sent := v.animateSentSteer(steerBubble, e.RunID, e.Text)
			launchProg, fromQueue := sent, false
			if launchProg == nil {
				launchProg = v.animateQueuePromotion(steerBubble, e.ID)
				fromQueue = launchProg != nil
			}
			s.paintBubbleOverlay(v, steerBubble, e.ID, 18, [4]float32{18, 18, 18, 18}, launchProg, fromQueue)
			steerBubble.Children(func() {
				s.messageDelegationBadges(p, e.ID, e.Delegations)
				if len(e.Skills) > 0 {
					s.messageSkillBadges(p, e.ID, e.Skills)
				}
				if len(e.Attachments) > 0 {
					s.messageAttachmentGrid(p, e.ID, e.Attachments)
				}
				steerTxt := strings.TrimSpace(e.Text)
				steerKey := e.ID + "/steer-txt"
				steerWrap := ui.Column().Key(steerKey + "-wrap").Selectable()
				steerWrap.Children(func() {
					ui.Text(steerTxt).Key(steerKey).Style(style.FontSize(13.5), style.LineHeight(1.5), style.TextColor(p.Text))
					s.renderMessageAnnotationPins(p, t.ID, steerKey, steerWrap)
				})
				s.attachSelectionContextMenu(steerWrap, t.ID, steerKey, func() string { return steerTxt })
			})
			steerMeta := ui.Row().Style(style.Align(style.Center), style.Gap(6), style.Padding(0, 4))
			styleLaunchingMeta(steerMeta, sent)

			steerMeta.Children(func() {
				ui.Icon(kubai.CornerDownRight()).Style(style.FontSize(12), style.TextColor(p.Accent), style.NoShrink(true))

				ui.Text(s.tr("Steering message")).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(p.Accent), style.SingleLine(true))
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

					ui.Text("·").Style(style.FontSize(11), style.TextColor(p.TextSubtle))

					ui.Text(s.tr(e.Status)).Style(style.FontSize(11.5), style.TextColor(stCol), style.SingleLine(true))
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
		s.centeredEventDivider(p, "handoff-"+e.ID, func() {
			if fromRT != "" {
				runtimeLogo(fromRT, 12)

				ui.Text(runtimeName(fromRT)).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(p.TextMuted), style.SingleLine(true), style.NoShrink(true))

				ui.Icon(kubai.ArrowRight()).Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.NoShrink(true))
			}
			if toRT != "" {
				runtimeLogo(toRT, 12)

				ui.Text(runtimeName(toRT)).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(p.Text), style.SingleLine(true), style.NoShrink(true))
			}
			dividerDot(p)

			ui.Text(note).Style(style.FontSize(11.5), style.TextColor(p.TextMuted), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
		})

	case "task":
		s.taskTimelineCard(p, t, e)
		s.chatHandoffs(t, e.ID)

	case "plan":
		s.planCard(p, t, v, e, isRunActive)

	case "event", "diagnostic":
		s.runtimeEventEntry(p, v, e, isRunActive)

	default:
		s.toolItem(p, v, e)
	}
}

func (s *desktop) chatHandoffs(t domain.Thread, entryID string) {
	open := ui.NewSignal(false)
	label := s.trSig("Handoffs")
	btn := settingsGlassButton(s.pal, "task-handoffs-"+entryID, label, kubai.GitFork(), true, false, false, nil).
		Style(style.AlignSelf(style.Start), style.Height(24), style.Margin(0, 0, 0, 15))
	liquidPopover("task-handoffs-pop-"+entryID, btn, open, overlay.Top, s.pal, s.themeWaveActive, func() {
		c := ui.Current()
		ui.Column().Style(
			style.Width(func() float32 { return min(400, max(0, c.Size().Get().Width-24)) }),
			style.Height(func() float32 { return min(360, max(0, c.Size().Get().Height-60)) }),
		).Children(func() { s.tasks(s.palPeek(), t) })
	})
}

func (s *desktop) assistantEntry(thread func() domain.Thread, v *sessionView, row func() timelineRow) {
	initial := ui.Untrack(row)
	e := initial.entry
	t := ui.Untrack(thread)
	rx := s.rxInit()
	data := v.entryDataSig(e)
	active := ui.NewMemo(func() bool {
		_ = rx.runsRev.Get()
		state := s.runStateFor(e.RunID)
		return state == domain.Dispatching || state == domain.Running
	})
	done := !active.Peek() || !initial.isStreaming || strings.EqualFold(e.Status, "completed")
	textSig := v.entryTextSig(e.ID, e.Text)
	doneSig := v.entryDoneSig(e.ID, done)
	// Some runtimes omit a completion status from a reply followed by a
	// newer entry in the same run. The timeline knows which reply is the tail.
	ui.Watch(func() [2]bool {
		return [2]bool{active.Get() && row().isStreaming, doneSig.Get()}
	}, func(state, _ [2]bool) {
		if !state[0] && !state[1] {
			doneSig.Set(true)
		}
	})
	arrived := v.liveArrived[e.ID]
	live := !done || arrived
	delete(v.liveArrived, e.ID)
	if live && e.RunID != "" {
		if v.streamedRuns == nil {
			v.streamedRuns = make(map[string]bool, 8)
		}
		v.streamedRuns[e.RunID] = true
	}

	showHeader := ui.NewMemo(func() bool { return !active.Get() && row().forceHeader })
	usage := ui.NewMemo(func() domain.UsageMetrics {
		if m := row().usage; !active.Get() && m != nil {
			return *m
		}
		return domain.UsageMetrics{}
	})
	showUsage := func() bool {
		m := usage.Get()
		return m.TokensPerSec > 0 || m.TotalTokens > 0 || m.OutputTokens > 0
	}
	type sender struct{ runtime, name string }
	identity := ui.NewMemo(func() sender {
		title := data.Get().Title
		rt := assistantRuntime(thread().Runtime, title)
		if title == "" {
			title = runtimeName(rt)
		}
		return sender{rt, title}
	})
	col := ui.Column().Key("asst-msg-"+e.ID).Style(
		style.Gap(7), style.Padding(2, 2), style.MinWidth(0), style.Width(style.Fill), s.messageArrivalOpacity(e.ID, live),
	)
	copyVisible, copyOpacity := chatCopyReveal(col, s.reduceMotion)
	copy := func(key string) {
		ui.Row().Style(style.Align(style.Center), style.NoShrink(true), ui.LiveOpacity(copyOpacity)).
			IgnoreInput(func() bool { return !copyVisible() }).Children(func() {
			s.copyAssistantText(key, textSig)
		})
	}
	meta := func() {
		ui.Dynamic(func() {
			m := row()
			p := s.pal()
			s.turnWarnings(p, m.key, m.warnings)
			s.turnHooks(v, m.key, m.hooks, !doneSig.Get())
		})
	}
	col.Children(func() {
		key := e.ID + "/md"
		shown, sourceDone := s.paceAssistantText(t.ID, key, v, textSig.Get, func() bool {
			return active.Get() && row().isStreaming && !doneSig.Get()
		}, arrived)
		inkDone := ui.NewSignal(true)
		revealed := func() bool { return sourceDone.Get() && inkDone.Get() }
		ui.Show(showHeader, func() {
			ui.Row().Style(style.Width(style.Fill), style.Height(24), style.Align(style.Center), style.Gap(8)).Children(func() {
				avatar := ui.Box().Style(
					style.Width(22), style.Height(22), style.Radius(7), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(p.SurfaceRaised), style.BorderColor(p.Border))
					}),
				)
				avatar.Children(func() {
					ui.DynamicOn(func() string { return identity.Get().runtime }, func(rt string) { runtimeLogo(rt, 13.5) })
				})
				ui.Text(func() string { return identity.Get().name }).Style(style.FontSize(12.5), style.FontWeight(620),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
				meta()
				ui.Spacer()
				ui.Show(func() bool { return revealed() && !showUsage() }, func() { copy(e.ID + "/copy-asst-hdr") })
			})
		})

		ui.Show(func() bool { return shown.Get() != "" || sourceDone.Get() }, func() {
			md := s.chatMarkdownCore(t, key, shown.Get, sourceDone.Get, live, lmarkdown.MarkdownProps{
				Variant: lmarkdown.Chat, LineHeight: 1.64, FullFeaturedCodeBlock: true, Smoothing: lmarkdown.Silky,
			}, false, t.Worktree)
			ui.Watch(func() bool { return chatMarkdownRevealed(md) }, func(done, _ bool) { inkDone.Set(done) })
		})
		ui.Watch(revealed, func(ready, _ bool) {
			if ready {
				delete(v.entryRevealing, e.ID)
			} else {
				if v.entryRevealing == nil {
					v.entryRevealing = make(map[string]bool, 16)
				}
				v.entryRevealing[e.ID] = true
			}
		})
		ui.OnCleanup(func() { delete(v.entryRevealing, e.ID) })
		ui.Show(func() bool {
			if !revealed() {
				return false
			}
			m := row()
			return showUsage() || (!showHeader.Get() && len(m.warnings)+len(m.hooks) > 0)
		}, func() {
			foot := ui.Row().Key(e.ID+"/footer").Style(
				style.Width(style.Fill), style.Height(22), style.Align(style.Center), style.Gap(7), style.Padding(2, 0, 0, 0),
				s.messageArrivalOpacity(e.ID+"/footer", live || v.seenLiveRuns[e.RunID]),
			)
			foot.Children(func() {
				ui.Show(func() bool { return !showHeader.Get() }, meta)
				ui.Show(showUsage, func() {
					ui.Dynamic(func() {
						_ = rx.language.Get()
						s.assistantUsage(s.pal(), usage.Get())
					})
				})
				ui.Spacer()
				copy(e.ID + "/copy-asst")
			})
		})
	})
}

// Pace the Markdown source before handing it to the retained renderer. Each
// update ends at a complete link, table row, or other safe text boundary.
func (s *desktop) paceAssistantText(threadID, key string, v *sessionView, source func() string, streaming func() bool, arrived bool) (*ui.Signal[string], *ui.Signal[bool]) {
	c := ui.Current()
	rx := s.rxInit()
	state := s.markdownStreamState(threadID, key)
	shown := ui.NewSignal("")
	revealed := ui.NewSignal(false)
	type streamInput struct {
		text                           string
		live, reduced, hidden, focused bool
	}
	var input streamInput
	started := false
	needsFrame := ui.NewSignal(false)
	step := func(now time.Time, snap bool) {
		active := input.live || (arrived && !state.pacer.initialized)
		prefix, pacing, snapped := state.pacer.stepWithOpts(now, input.text, active, input.reduced, snap)
		if !input.reduced && (active || pacing) {
			// Holding an incomplete link can leave an emphasis opener at
			// the end of the prefix. Recheck that new edge before publishing.
			for end := safeMarkdownStreamEnd(prefix, true); end < len(prefix); end = safeMarkdownStreamEnd(prefix, true) {
				prefix = prefix[:end]
			}
		}
		state.snap = snap || snapped || input.reduced
		started = true
		shown.Set(prefix)
		revealed.Set(!input.live && !pacing)
		needsFrame.Set(pacing)
	}
	ui.Watch(needsFrame.Get, func(needed, _ bool) {
		if needed {
			ui.OnFrame(func(f ui.Frame) bool {
				if f.Now.After(state.pacer.lastAt) {
					step(f.Now, false)
				}
				return needsFrame.Peek()
			})
		}
	})
	ui.Watch(func() streamInput {
		return streamInput{source(), streaming(), s.reduceMotion(), rx.windowHidden.Get(), rx.windowFocused.Get()}
	}, func(next, _ streamInput) {
		input = next
		if next.hidden {
			needsFrame.Set(false)
			return
		}
		now := c.Now()
		snap := s.snapTimelineStream(v, now) || (!started && state.pacer.initialized && !state.mounted)
		if snap || next.reduced || !needsFrame.Peek() {
			step(now, snap)
		}
	})
	return shown, revealed
}

func assistantRuntime(fallback, title string) string {
	switch strings.ToLower(strings.TrimSpace(title)) {
	case "codex":
		return "codex"
	case "claude code", "claude":
		return "claude"
	case "agy":
		return "agy"
	case "pi":
		return "pi"
	case "dim", "dimagent", "dimcode":
		return "dim"
	default:
		return fallback
	}
}

func (s *desktop) assistantUsage(p palette, m domain.UsageMetrics) {
	if m.TokensPerSec > 0 {
		ui.Row().Style(style.Align(style.Center), style.Gap(4), style.NoShrink(true)).Children(func() {
			ui.Icon(kubai.Activity()).Style(style.Width(11.5), style.Height(11.5), style.FontSize(11.5), style.TextColor(p.IconMuted), style.NoShrink(true))
			ui.Text(formatSpeedTPS(m.TokensPerSec)).Style(style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true))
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
			ui.Text("·").Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true))
		}
		ui.Text(strings.Join(parts, " · ")).Style(style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true))
	}
	if percent, ok := m.CacheHitRate(); ok {
		label := fmt.Sprintf("%.1f%% cache", percent)
		if s.isZH() {
			label = fmt.Sprintf("%s %.1f%%", s.tr("Hit"), percent)
		}
		if percent >= 50 {
			bg, fg := p.SuccessSurface.Alpha(0.78), p.Success
			if p.Dark {
				bg, fg = p.Success.Alpha(0.10), p.Success.Alpha(0.86)
			}
			ui.Row().Style(style.Height(18), style.Padding(0, 6), style.Radius(5), style.Align(style.Center), style.NoShrink(true), style.Background(bg)).Children(func() {
				ui.Text(label).Style(style.FontFeatures("tnum"), style.FontSize(10.5), style.FontWeight(540), style.TextColor(fg), style.SingleLine(true))
			})
		} else {
			if len(parts) > 0 || m.TokensPerSec > 0 {
				ui.Text("·").Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true))
			}
			ui.Text(label).Style(style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(540), style.TextColor(p.TextSubtle), style.SingleLine(true))
		}
	}
	if m.ServiceTier != "" {
		s.speedTierBadge(p, domain.ServiceTier(m.ServiceTier))
	}
}

func chatCopyReveal(host ui.Element, reduced func() bool) (func() bool, *ui.Animated) {
	hover := ui.NewSignal(false)
	visible := func() bool { return hover.Get() || host.FocusWithin() }
	host.OnHover(hover.Set)
	alpha := ui.NewAnimated(0, ui.Animation{Duration: 140 * time.Millisecond, NonMotion: true})
	ui.Watch(func() [2]bool { return [2]bool{visible(), reduced()} }, func(state, _ [2]bool) {
		if state[1] {
			alpha.Jump(boolToF32(state[0]))
		} else {
			alpha.Set(boolToF32(state[0]))
		}
	})
	return visible, alpha
}

func (s *desktop) copyAssistantText(key string, source *ui.Signal[string]) {
	c := ui.Current()
	copied := ui.NewSignal(false)
	var cancel func()
	ui.OnCleanup(func() {
		if cancel != nil {
			cancel()
		}
	})
	label := func() string {
		if copied.Get() {
			return s.trSig("Copied")()
		}
		return s.trSig("Copy")()
	}
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Width(24), style.Height(24), style.Radius(4), style.Align(style.Center), style.Justify(style.Center),
		style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.TextColor(p.TextMuted), style.Hover(style.Background(p.SurfaceHover), style.TextColor(p.Text)),
				style.When(copied, style.TextColor(p.Success)), p.TransitionAttr)
		}),
	)
	btn.Children(func() {
		ui.Icon(func() *ui.SVG {
			if copied.Get() {
				return kubai.Check()
			}
			return kubai.Copy()
		}).Style(style.FontSize(14))
	}).OnClick(func() {
		c.Clipboard().SetText(normalizeMarkdownDirectives(source.Peek()))
		copied.Set(true)
		if cancel != nil {
			cancel()
		}
		cancel = c.After(2*time.Second, func() {
			cancel = nil
			copied.Set(false)
		})
	})
	overlay.Tooltip(btn, label, overlay.TooltipProps{})
}

func styleLaunchingMeta(el ui.Element, launch *ui.Animated) {
	if launch == nil {
		return
	}
	visible := func() bool { return launch.Get() >= 0.78 }
	el.Style(ui.LiveOpacity(func() float32 { return boolToF32(visible()) })).
		IgnoreInput(func() bool { return !visible() })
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

func (s *desktop) resultNotice(p palette, t domain.Thread, v *sessionView, e domain.Entry) {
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
		ui.Box().Key("failed-card-"+e.ID).Style(style.Width(style.Fill), style.Padding(4, 0, 6, 4)).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(2, 0, 4, 14), style.Gap(6), style.BorderColor(p.FailAccent.Alpha(0.80)), style.BorderWidth(0, 0, 0, 2)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
					ui.Box().Style(style.Width(20), style.Height(20)).Style(style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true)).Children(func() {
						ui.Icon(kubai.CircleAlert()).Style(style.Width(14), style.Height(14)).Style(style.FontSize(14), style.TextColor(p.FailAccent), style.NoShrink(true))
					})
					ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(6), style.Align(style.Center)).Children(func() {
						ui.Text(orbAgentDisplayName(t.Runtime)+" · "+orbPhaseStatusText(phaseError, zh)).
							Style(style.FontSize(12.5), style.FontWeight(620), style.TextColor(p.FailAccent), style.SingleLine(true))

						ui.Text(s.tr("Runtime error")).Style(style.FontSize(11.5), style.TextColor(p.TextSubtle), style.SingleLine(true))
					})

					contBtn := ui.ButtonBase().Key("failed-continue-"+e.ID).Label(contLbl).
						Style(style.Height(22), style.Padding(0, 8), style.Gap(5), style.Radius(5), style.Align(style.Center), style.NoShrink(true), style.Background(p.AccentSurface), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.28)), style.Cursor(style.CursorPointer)).Disabled(func() bool { return !s.rxInit().connected.Get() }).Style(p.TransitionAttr)

					contBtn.Style(style.Hover(style.Background(p.Accent.Alpha(0.18)), style.BorderColor(p.Accent.Alpha(0.45))))
					contBtn.Children(func() {
						ui.Icon(kubai.CornerDownRight()).Style(style.Width(11.5), style.Height(11.5)).Style(style.FontSize(11.5), style.TextColor(p.Accent), style.NoShrink(true))

						ui.Text(contLbl).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(p.Accent), style.SingleLine(true))
					}).OnClick(func() {
						v.setDraft(contLbl)
						s.send(t.ID)
					})

					if r, ok := s.run(e.RunID); ok && strings.TrimSpace(r.Input) != "" {
						retryInput := r.Input
						retryBtn := ui.ButtonBase().Key("failed-retry-"+e.ID).Label(s.tr("Retry")).
							Style(style.Height(22), style.Padding(0, 7), style.Gap(5), style.Radius(5), style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer)).Disabled(func() bool { return !s.rxInit().connected.Get() }).Style(p.TransitionAttr)

						retryBtn.Style(style.Hover(style.Background(p.SurfaceHover)))
						retryBtn.Children(func() {
							ui.Icon(kubai.RotateCw()).Style(style.Width(11.5), style.Height(11.5)).Style(style.FontSize(11.5), style.TextColor(p.Text), style.NoShrink(true))

							ui.Text(s.tr("Retry")).Style(style.FontSize(11.5), style.FontWeight(560), style.TextColor(p.Text), style.SingleLine(true))
						}).OnClick(func() {
							v.setDraft(retryInput)
							s.send(t.ID)
						})
					}

					if detail != "" {
						diagPayload := fmt.Sprintf("runtime=%s run=%s\n%s", t.Runtime, e.RunID, detail)
						ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							ui.Text(s.tr("Copy diagnostics")).Style(style.FontSize(11), style.TextColor(p.TextMuted), style.SingleLine(true))

							action.CopyButton(diagPayload, action.CopyButtonProps{Size: ltheme.Small}).Key("failed-copy-" + e.ID)
						})
					}
				})

				if detail != "" {
					ui.ScrollView().Key("failed-scroll-"+e.ID).Style(style.MaxHeight(130), style.Width(style.Fill), style.Padding(2, scrollbarCompactGutter, 2, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
						ui.Text(detail).Style(style.Font(p.CodeFont), style.FontSize(11.5), style.LineHeight(1.5), style.TextColor(p.FailAccent)).Selectable()
					})
				}
			})
		})
		return
	}

	if state == domain.Interrupted && p.Nebula {
		// Flat borderless interrupted trace row (no pill card).
		ui.Row().Key("interrupted-card-"+e.ID).Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 4), style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Box().Style(style.Width(20), style.Height(20)).Style(style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true)).Children(func() {
				ui.Icon(kubai.CirclePause()).Style(style.Width(14), style.Height(14)).Style(style.FontSize(14), style.TextColor(p.TextMuted), style.NoShrink(true))
			})

			ui.Text(orbAgentDisplayName(t.Runtime)+" · "+orbPhaseStatusText(phaseInterrupted, s.isZH())).
				Style(style.FontSize(12.5), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true))

			if detail != "" && detail != title {
				ui.Text("· "+detail).Style(style.FontSize(11.5), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(320))
			}
		})
		return
	}

	isMultiLine := strings.Contains(detail, "\n") || resultDisplayWidth(detail) > 76

	if !isMultiLine {
		s.centeredEventDivider(p, "result-"+e.ID, func() {
			ui.Icon(iconSVG).Style(style.FontSize(12), style.TextColor(accent), style.NoShrink(true))

			ui.Text(title).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(titleCol), style.SingleLine(true), style.NoShrink(true))
			if detail != "" && detail != title {
				dividerDot(p)

				ui.Text(detail).Style(style.FontSize(11.5), style.TextColor(p.TextMuted), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
			}
		})
		return
	}

	s.expandableCenteredEventDivider(p, v, "result:"+e.ID, iconSVG, accent, false, title, titleCol, detail)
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
	p palette, t domain.Thread, v *sessionView,
	e domain.Entry, pm domain.PeerMessageEnvelope,
	isSteer, legacyEmpty bool,
) {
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
	ui.Column().Key(wrapKey).Style(style.Width(style.Fill), style.Align(style.End)).Children(func() {
		bubbleWrap := ui.Column().Key(wrapKey+"/wrap").Style(style.Align(style.End), style.MaxWidth(580), style.Gap(4))
		bubbleWrap.Children(func() {
			bubble := ui.Column().Key(wrapKey+"/bub").Style(style.MinWidth(240), style.MaxWidth(580), style.Overflow(style.Clip), style.Background(peerBg), style.BorderWidth(1), style.BorderColor(peerBorder), style.Radius(14, 14, 4, 14))
			if !p.Dark {
				bubble.Style(style.Shadow(style.BoxShadow{Y: 2, Blur: 10, Color: peerAccent.Alpha(0.08)}))
			}
			s.paintBubbleOverlay(v, bubble, e.ID, 14, [4]float32{14, 14, 4, 14}, nil, false)
			bubble.Children(func() {
				// 1. Fixed structured header strip: [Peer session badge] · From · [Agent logo + Sender session title]

				ui.Row().Key(wrapKey+"/hdr").Style(style.Width(style.Fill), style.Padding(7, 12), style.Gap(7), style.Align(style.Center), style.Background(peerHeaderBg)).Children(func() {
					ui.Row().Style(style.Height(20), style.Padding(0, 7), style.Gap(4), style.Radius(999), style.Align(style.Center), style.NoShrink(true), style.Background(peerBadgeBg)).Children(func() {
						ui.Icon(kubai.Link2()).Style(style.Width(11), style.Height(11)).Style(style.FontSize(11), style.TextColor(peerAccent), style.NoShrink(true))

						ui.Text(s.tr("Peer session")).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(peerAccent), style.SingleLine(true))
					})

					ui.Text(s.tr("From")).Style(style.FontSize(11.5), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))

					if hasThread {
						senderBtn := ui.ButtonBase().Key(wrapKey+"/sender").Label(senderTitle).
							Style(style.Height(22), style.Padding(0, 6), style.Gap(5), style.Radius(6), style.Align(style.Center), style.MinWidth(0), style.Cursor(style.CursorPointer)).Style(p.TransitionAttr)

						senderBtn.Style(style.Hover(style.Background(peerAccent.Alpha(0.14))))
						senderBtn.Children(func() {
							if senderRT != "" {
								runtimeLogo(senderRT, 12)
							}

							ui.Text(senderTitle).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(310))

							ui.Icon(kubai.ArrowRight()).Style(style.Width(11), style.Height(11)).Style(style.FontSize(11), style.TextColor(peerAccent.Alpha(0.82)), style.NoShrink(true))
						}).OnClick(func() {
							s.selectThread(targetThread)
						})
						tip := s.tr("Open source session") + " · " + senderTitle
						if senderRT != "" {
							tip += " (" + runtimeName(senderRT) + ")"
						}
						overlay.Tooltip(senderBtn, tip, overlay.TooltipProps{})
					} else {
						ui.Row().Style(style.Height(22), style.Padding(0, 4), style.Gap(5), style.Align(style.Center), style.MinWidth(0)).Children(func() {
							if senderRT != "" {
								runtimeLogo(senderRT, 12)
							}

							ui.Text(senderTitle).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(320))
						})
					}
				})

				// Hairline divider separating fixed header from message body

				ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(peerDivider))

				// 2. Fixed body area
				ui.Column().Key(wrapKey+"/body").Style(style.Width(style.Fill), style.Padding(9, 13, 10, 13), style.Gap(6)).Children(func() {
					if body != "" {
						peerKey := wrapKey + "/peer-txt"
						peerWrap := ui.Column().Key(peerKey + "-wrap").Style(style.Width(style.Fill)).Selectable()
						peerWrap.Children(func() {
							ui.Text(body).Key(peerKey).Style(style.FontSize(p.ChatFontSize), style.LineHeight(1.56), style.TextColor(p.Text))
							s.renderMessageAnnotationPins(p, t.ID, peerKey, peerWrap)
						})
						s.attachSelectionContextMenu(peerWrap, t.ID, peerKey, func() string { return body })
					} else if legacyEmpty {
						ui.Text(s.tr("Earlier peer message (content not recorded)")).
							Style(style.FontSize(12.5), style.LineHeight(1.45), style.TextColor(p.TextSubtle))
					}
				})
			})

			// 3. Fixed meta footer row below bubble

			visible, opacity := chatCopyReveal(bubbleWrap, s.reduceMotion)
			ui.Row().Key(wrapKey+"/meta").Style(style.Align(style.Center), style.Gap(6), style.Padding(0, 4)).Children(func() {
				if body != "" {
					ui.Row().Style(style.Align(style.Center), style.NoShrink(true), ui.LiveOpacity(opacity)).
						IgnoreInput(func() bool { return !visible() }).Children(func() {
						action.CopyButton(body, action.CopyButtonProps{Size: ltheme.Small}).Key(e.ID + "/copy-peer")
					})
				}
				ui.Icon(kubai.CornerDownRight()).Style(style.FontSize(12), style.TextColor(peerAccent), style.NoShrink(true))
				if isSteer {
					ui.Text(s.tr("Peer steering")).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(peerAccent), style.SingleLine(true))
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

						ui.Text("·").Style(style.FontSize(11), style.TextColor(p.TextSubtle))

						ui.Text(s.tr(e.Status)).Style(style.FontSize(11.5), style.TextColor(stCol), style.SingleLine(true))
					}
				} else {
					ui.Text(s.tr("Peer wake")).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(peerAccent), style.SingleLine(true))
					if r, ok := s.run(e.RunID); ok && r.State == domain.Queued {
						display.Tag(s.tr("Queued"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
						lobeBtn(p, e.ID+"/remove", s.tr("Withdraw"), btnOpts{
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
