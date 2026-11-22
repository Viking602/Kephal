package ui

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/code"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

type parsedPlanStep struct {
	Step   string `json:"step"`
	Status string `json:"status"`
}

type parsedPlan struct {
	Explanation string
	Steps       []parsedPlanStep
	Markdown    string
}

func parsePlanEntry(raw string) parsedPlan {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return parsedPlan{}
	}
	if strings.HasPrefix(trimmed, "{") {
		var body struct {
			Explanation string           `json:"explanation"`
			Steps       []parsedPlanStep `json:"steps"`
			Plan        []parsedPlanStep `json:"plan"`
		}
		if err := json.Unmarshal([]byte(trimmed), &body); err == nil {
			steps := body.Steps
			if len(steps) == 0 {
				steps = body.Plan
			}
			if len(steps) > 0 || strings.TrimSpace(body.Explanation) != "" {
				return parsedPlan{
					Explanation: strings.TrimSpace(body.Explanation),
					Steps:       steps,
				}
			}
		}
	}
	return parsedPlan{Markdown: trimmed}
}

// planCard renders a unified live execution plan / checklist card for Codex
// (`turn/plan/updated`, `item/plan/delta`), Claude Code (`TodoWrite`), and AGY (`plan`).
func (s *desktop) planCard(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry, isRunActive bool) {
	plan := parsePlanEntry(e.Text)
	if len(plan.Steps) == 0 && plan.Explanation == "" && plan.Markdown == "" {
		return
	}

	doneCount, activeCount := 0, 0
	for _, st := range plan.Steps {
		switch strings.ToLower(strings.TrimSpace(st.Status)) {
		case "completed", "done":
			doneCount++
		case "inprogress", "in_progress", "running":
			activeCount++
		}
	}
	totalSteps := len(plan.Steps)
	allDone := totalSteps > 0 && doneCount == totalSteps
	isLive := isRunActive && e.Status != "completed" && e.Status != "failed" && e.Status != "interrupted" && !allDone

	// Structured step plans render as a compact inline timeline track link
	// ("≡ 执行计划 3/6 · 当前步骤  >") while the interactive vertical-rail checklist
	// animates open from the floating Execution Track dock above the composer.
	if totalSteps > 0 && plan.Markdown == "" {
		activeStep := ""
		for _, st := range plan.Steps {
			norm := strings.ToLower(strings.TrimSpace(st.Status))
			if norm == "inprogress" || norm == "in_progress" || norm == "running" {
				activeStep = strings.TrimSpace(st.Step)
				break
			}
		}
		if activeStep == "" {
			if allDone {
				activeStep = s.tr("All steps completed")
			} else {
				for _, st := range plan.Steps {
					norm := strings.ToLower(strings.TrimSpace(st.Status))
					if norm != "completed" && norm != "done" {
						activeStep = strings.TrimSpace(st.Step)
						break
					}
				}
			}
		}
		row := ui.ButtonBase(c.Key("plan-inline-"+e.ID)).Label(s.tr("Execution plan")).
			FillWidth().MaxWidth(760).Height(30).Padding(0, 6, 0, 2).Gap(7).Radius(8).
			AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
		if row.Hovered() {
			row.Background(p.SurfaceHover.Alpha(0.5))
		}
		row.Children(func() {
			icCol := p.IconMuted
			if allDone {
				icCol = p.Success
			} else if isLive {
				icCol = p.TextMuted
			}
			ui.Icon(c, lucide.ListChecks()).FontSize(13.5).TextColor(icCol).Shrink(0)
			ui.Text(c, s.tr("Execution plan")).FontSize(12.5).FontWeight(500).TextColor(p.TextMuted).SingleLine().Shrink(0)
			ui.Text(c, fmt.Sprintf("%d/%d", doneCount, totalSteps)).Font("monospace").FontFeatures("tnum").
				FontSize(12).FontWeight(540).TextColor(p.TextMuted).SingleLine().Shrink(0)
			if activeStep != "" {
				ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				ui.Text(c, activeStep).FontSize(12.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			} else {
				ui.Spacer(c)
			}
			ui.Icon(c, lucide.ChevronRight()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
		}).OnClick(func() {
			v.planDismissedID = ""
			v.planCapsuleOpen = !v.planCapsuleOpen
		})
		return
	}

	cardBg := p.SurfaceRaised
	borderCol := p.Border
	if p.Dark {
		cardBg = p.Surface
		borderCol = p.BorderSubtle
	}
	if isLive {
		borderCol = p.Accent.Alpha(0.32)
	} else if allDone {
		borderCol = p.Success.Alpha(0.28)
	}

	tileBg, tileBorder, tileFg := p.AccentSurface, p.Accent.Alpha(0.24), p.Accent
	if allDone {
		tileBg, tileBorder, tileFg = p.SuccessSurface, p.Success.Alpha(0.24), p.Success
	}

	// Default expanded while live or compact; remember explicit user toggle in v.expanded.
	expKey := "plan:" + e.ID
	if _, exists := v.expanded[expKey]; !exists {
		v.expanded[expKey] = isLive || totalSteps <= 8
	}

	acc := ui.AccordionBase(c.Key("plan-acc-" + e.ID))
	openPtr := syncDisclosureState(acc.Root, v.expanded, expKey)

	card := acc.Root.FillWidth().MaxWidth(760).Radius(10).Background(cardBg).Border(1, borderCol).Clip()
	if !p.Dark {
		card.Shadow(0, 1, 3, 0, ui.RGBA(15, 23, 42, 0.04))
	}
	card.Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()

		tr := sec.Trigger.FillWidth().Padding(8, 12).Gap(9).AlignItems(ui.Center).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		if tr.Hovered() {
			tr.Background(p.SurfaceHover.Alpha(0.55))
		}
		tr.Children(func() {
			ui.Box(c).Size(24, 24).Radius(6).Center().Shrink(0).
				Background(tileBg).Border(1, tileBorder).Children(func() {
				ui.Icon(c, lucide.ListChecks()).FontSize(13).TextColor(tileFg)
			})

			title := s.tr("Execution plan")
			if totalSteps == 0 && plan.Markdown != "" {
				title = s.tr("Implementation plan")
			}
			ui.Text(c, title).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine()

			if totalSteps > 0 {
				badgeBg, badgeFg := p.AccentSurface, p.Accent
				if allDone {
					badgeBg, badgeFg = p.SuccessSurface, p.Success
				}
				ui.Row(c).Height(19).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(badgeBg).Children(func() {
					ui.Text(c, fmt.Sprintf("%d/%d", doneCount, totalSteps)).Font("monospace").FontFeatures("tnum").
						FontSize(10.5).FontWeight(600).TextColor(badgeFg).SingleLine()
				})

				// Smooth animated progress bar
				ratio := float32(doneCount) / float32(totalSteps)
				track := ui.Box(c.Key("plan-bar-"+e.ID)).Width(54).Height(4).Radius(999).
					Background(p.SurfaceHover).Clip().Shrink(0)
				fillW := track.AnimateTo("fill", 54*ratio, motion.Smooth(280*time.Millisecond))
				fillCol := p.Accent
				if allDone {
					fillCol = p.Success
				}
				track.Children(func() {
					if fillW > 0.5 {
						ui.Box(c).Width(fillW).Height(4).Radius(999).Background(fillCol)
					}
				})
			} else if isLive {
				ui.Row(c).Height(19).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(p.AccentSurface).Children(func() {
					ui.Text(c, s.tr("Drafting…")).FontSize(10.5).FontWeight(540).TextColor(p.Accent).SingleLine()
				})
			}

			ui.Spacer(c)

			if activeCount > 0 && isLive {
				for _, st := range plan.Steps {
					ls := strings.ToLower(strings.TrimSpace(st.Status))
					if ls == "inprogress" || ls == "in_progress" || ls == "running" {
						if !*openPtr {
							ui.Text(c, truncateInline(st.Step, 42)).FontSize(11.5).TextColor(p.TextMuted).
								SingleLine().Ellipsis("…").MaxWidth(260)
						}
						break
					}
				}
			}

			ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
		})

		panel := sec.Panel(func() {
			ui.Column(c).FillWidth().Padding(8, 12, 11, 12).Gap(7).
				BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
				if plan.Explanation != "" {
					ui.Text(c, plan.Explanation).FontSize(12).LineHeight(1.48).TextColor(p.TextMuted).Selectable()
				}
				if totalSteps > 0 {
					ui.Column(c).FillWidth().Gap(5).Children(func() {
						for i, st := range plan.Steps {
							stLower := strings.ToLower(strings.TrimSpace(st.Status))
							ui.Row(c.Key(fmt.Sprintf("plan-step-%s-%d", e.ID, i))).FillWidth().Gap(8).AlignItems(ui.Start).Children(func() {
								ui.Box(c).Size(16, 18).Center().Shrink(0).Children(func() {
									switch stLower {
									case "completed", "done":
										ui.Icon(c, lucide.CircleCheck()).FontSize(13).TextColor(p.Success)
									case "inprogress", "in_progress", "running":
										if isRunActive {
											spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(13).TextColor(p.Accent)
											spin.Rotate(spin.Loop("plan-spin", 1100*time.Millisecond, ui.Linear) * 360)
										} else {
											ui.Icon(c, lucide.CircleDot()).FontSize(13).TextColor(p.Accent)
										}
									default:
										ui.Icon(c, lucide.Circle()).FontSize(12.5).TextColor(p.TextSubtle)
									}
								})
								switch stLower {
								case "completed", "done":
									ui.Text(c, st.Step).FontSize(12.5).LineHeight(1.45).TextColor(p.TextMuted).MinWidth(0).Grow(1)
								case "inprogress", "in_progress", "running":
									if isRunActive {
										display.Text(c, st.Step, display.TextProps{
											FontSize: 12.5,
											Type:     display.TextDefault,
											Shiny:    true,
										}).MinWidth(0).Grow(1)
									} else {
										ui.Text(c, st.Step).FontSize(12.5).FontWeight(560).LineHeight(1.45).TextColor(p.Text).MinWidth(0).Grow(1)
									}
								default:
									ui.Text(c, st.Step).FontSize(12.5).LineHeight(1.45).TextColor(p.TextMuted).MinWidth(0).Grow(1)
								}
							})
						}
					})
				} else if plan.Markdown != "" {
					s.chatMarkdown(c, t, e.ID+"/plan-md", plan.Markdown, lmarkdown.MarkdownProps{
						Variant:     lmarkdown.Chat,
						FontSize:    12.5,
						LineHeight:  1.52,
						Animated:    isLive,
						Smoothing:   lmarkdown.Balanced,
						Granularity: lmarkdown.ByChar,
					})
				}
			})
		})
		if panel != (ui.Element{}) {
			panel.Opacity(prog)
		}
	})
}

func jsonInt64Field(obj map[string]any, keys ...string) int64 {
	if len(obj) == 0 {
		return 0
	}
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			switch n := v.(type) {
			case float64:
				return int64(n)
			case int64:
				return n
			case int:
				return int64(n)
			}
		}
	}
	return 0
}

func formatResetClock(ts int64) string {
	if ts <= 0 {
		return ""
	}
	// Handle both Unix seconds and Unix milliseconds.
	if ts > 1_000_000_000_000 {
		ts /= 1000
	}
	tm := time.Unix(ts, 0).Local()
	if time.Since(tm) > 24*time.Hour {
		return ""
	}
	return tm.Format("15:04")
}

func (s *desktop) humanizeEventReason(raw string) string {
	r := strings.TrimSpace(raw)
	if r == "" {
		return ""
	}
	switch r {
	case "highRiskCyberActivity":
		return s.tr("Safety policy")
	case "rateLimitExceeded":
		return s.tr("Rate limited")
	case "serverOverloaded":
		return s.tr("Server overloaded")
	case "five_hour":
		return "5h"
	case "seven_day":
		return "7d"
	default:
		return r
	}
}

func firstNonEmptyLine(s string) string {
	for _, line := range strings.Split(s, "\n") {
		if t := strings.TrimSpace(line); t != "" {
			return t
		}
	}
	return strings.TrimSpace(s)
}

func (s *desktop) centeredEventDivider(c *ui.Context, p palette, key string, content func()) {
	ui.Row(c.Key(key)).FillWidth().AlignItems(ui.Center).Gap(10).Padding(4, 0).Children(func() {
		ui.Box(c).Grow(1).MinWidth(16).Height(1).Background(p.BorderSubtle)
		ui.Row(c).Height(26).Padding(0, 10).Gap(6).Radius(999).AlignItems(ui.Center).Shrink(1).MinWidth(0).
			Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition).Children(content)
		ui.Box(c).Grow(1).MinWidth(16).Height(1).Background(p.BorderSubtle)
	})
}

func dividerDot(c *ui.Context, p palette) {
	ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
}

func (s *desktop) expandableCenteredEventDivider(
	c *ui.Context,
	p palette,
	v *sessionView,
	key string,
	ic *ui.SVG,
	icCol ui.Color,
	spinIcon bool,
	label string,
	titleCol ui.Color,
	fullText string,
) {
	preview := firstNonEmptyLine(fullText)
	acc := ui.AccordionBase(c.Key(key + "/acc"))
	openPtr := syncDisclosureState(acc.Root, v.expanded, key)
	acc.Root.FillWidth().Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()
		tr := sec.Trigger.FillWidth().AlignItems(ui.Center).Gap(10).Padding(4, 0).Cursor(ui.CursorPointer)
		tr.Children(func() {
			ui.Box(c).Grow(1).MinWidth(16).Height(1).Background(p.BorderSubtle)
			pillBg := p.Surface
			if tr.Hovered() {
				pillBg = p.SurfaceHover
			}
			ui.Row(c).Height(26).Padding(0, 10).Gap(6).Radius(999).AlignItems(ui.Center).
				Shrink(1).MinWidth(0).MaxWidth(620).
				Background(pillBg).Border(1, p.BorderSubtle).Transition(p.Transition).Children(func() {
				iconEl := ui.Icon(c, ic).FontSize(12).TextColor(icCol).Shrink(0)
				if spinIcon {
					iconEl.Rotate(iconEl.Loop(key+"/spin", 1100*time.Millisecond, ui.Linear) * 360)
				}
				ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(titleCol).SingleLine().Shrink(0)
				dividerDot(c, p)
				ui.Text(c, preview).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
				ui.Icon(c, lucide.ChevronRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
			})
			ui.Box(c).Grow(1).MinWidth(16).Height(1).Background(p.BorderSubtle)
		})
		panel := sec.Panel(func() {
			ui.Column(c).FillWidth().AlignItems(ui.Center).Padding(2, 16, 4, 16).Children(func() {
				ui.Column(c).FillWidth().MaxWidth(640).Padding(8, 11).Gap(6).Radius(10).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
						ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(titleCol).SingleLine()
						ui.Spacer(c)
						action.CopyButton(c.Key("copy-"+key), fullText, action.CopyButtonProps{Size: ltheme.Small})
					})
					ui.Scroll(c.Key("body-"+key)).MaxHeight(140).FillWidth().Padding(6, 9).Radius(7).
						Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
						ui.Text(c, fullText).Font("monospace").FontSize(11.5).LineHeight(1.48).TextColor(p.TextMuted).Selectable()
					})
				})
			})
		})
		if panel != (ui.Element{}) {
			panel.Opacity(prog)
		}
	})
}

func runtimeEventMessage(obj map[string]any, trailing string) string {
	if msg := jsonStringField(obj, "message", "rationale", "summary", "review", "status", "detail", "error"); msg != "" {
		return msg
	}
	return trailing
}

// runtimeEventEntry renders runtime lifecycle events (`Kind: "event"`) and
// diagnostics (`Kind: "diagnostic"`): context compaction, checkpoints, model
// reroutes, rate-limit meters, hooks, guardian auto-reviews, retryable errors,
// auth notices, and warnings.
func (s *desktop) runtimeEventEntry(c *ui.Context, p palette, v *sessionView, e domain.Entry, isRunActive bool) {
	obj, trailing := splitLeadingJSONObject(e.Text)
	titleKey := strings.ToLower(strings.TrimSpace(e.Title))
	zh := s.isZH()

	msgText := runtimeEventMessage(obj, trailing)

	switch titleKey {
	case "compact", "checkpoint", "review_mode":
		var ic *ui.SVG
		var text string
		switch titleKey {
		case "compact":
			ic = lucide.Minimize2()
			trigger := jsonStringField(obj, "trigger")
			preTok := jsonInt64Field(obj, "preTokens", "pre_tokens")
			postTok := jsonInt64Field(obj, "postTokens", "post_tokens")
			if trigger == "manual" {
				text = s.tr("Context compacted")
			} else {
				text = s.tr("Context auto-compacted")
			}
			if preTok > 0 && postTok > 0 {
				text += fmt.Sprintf(" · %s → %s tok", formatTokenCount(preTok), formatTokenCount(postTok))
			} else if preTok > 0 {
				text += fmt.Sprintf(" · %s tok", formatTokenCount(preTok))
			}
		case "checkpoint":
			ic = lucide.Sparkles()
			text = s.tr("Checkpoint saved")
			if msgText != "" && msgText != "auto" {
				text += " · " + truncateInline(msgText, 48)
			}
		case "review_mode":
			ic = lucide.Eye()
			mode := strings.ToLower(jsonStringField(obj, "mode"))
			if mode == "exited" {
				text = s.tr("Exited review mode")
			} else {
				text = s.tr("Entered review mode")
			}
			if rev := jsonStringField(obj, "review"); rev != "" {
				text += " · " + truncateInline(rev, 42)
			}
		}
		s.centeredEventDivider(c, p, "ev-div-"+e.ID, func() {
			ui.Icon(c, ic).FontSize(12).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, text).FontSize(11.5).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
		})
		return

	case "reroute":
		fromM := jsonStringField(obj, "fromModel")
		toM := jsonStringField(obj, "toModel")
		reason := s.humanizeEventReason(jsonStringField(obj, "reason"))
		s.centeredEventDivider(c, p, "ev-reroute-"+e.ID, func() {
			if fromM != "" {
				if prov := inferModelProvider(fromM, ""); prov != "" {
					runtimeLogo(c, prov, 12)
				}
				ui.Text(c, shortModelDisplay(fromM)).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Shrink(0)
				if toM != "" {
					ui.Icon(c, lucide.ArrowRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
				}
			}
			if toM != "" {
				if prov := inferModelProvider(toM, ""); prov != "" {
					runtimeLogo(c, prov, 12)
				}
				ui.Text(c, shortModelDisplay(toM)).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
			}
			if fromM != "" || toM != "" {
				dividerDot(c, p)
			} else {
				ui.Icon(c, lucide.Shuffle()).FontSize(12).TextColor(p.Info).Shrink(0)
			}
			ui.Text(c, s.tr("Model rerouted")).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Shrink(0)
			if reason != "" {
				dividerDot(c, p)
				ui.Text(c, reason).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			}
		})
		return

	case "ratelimit":
		used := jsonInt64Field(obj, "usedPercent")
		resetsAt := jsonInt64Field(obj, "resetsAt")
		limitName := s.humanizeEventReason(jsonStringField(obj, "limitName"))
		depleted := jsonBoolField(obj, "depleted")
		isHard := e.Status == "failed" || used >= 100 || depleted

		toneCol := p.Warning
		titleCol := p.Text
		label := s.tr("Quota warning")
		if isHard {
			toneCol = p.Danger
			titleCol = p.Danger
			label = s.tr("Rate limit reached")
		}
		s.centeredEventDivider(c, p, "ev-rl-"+e.ID, func() {
			ui.Icon(c, lucide.Gauge()).FontSize(12).TextColor(toneCol).Shrink(0)
			ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(titleCol).SingleLine().Shrink(0)
			if limitName != "" {
				dividerDot(c, p)
				ui.Text(c, limitName).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Shrink(0)
			}
			if depleted {
				dividerDot(c, p)
				ui.Text(c, s.tr("Credits depleted")).FontSize(11.5).FontWeight(540).TextColor(toneCol).SingleLine().Shrink(0)
			} else if used > 0 {
				clamped := min(int64(100), max(int64(0), used))
				dividerDot(c, p)
				ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Box(c).Width(36).Height(4).Radius(999).Background(p.TextSubtle.Alpha(0.25)).Clip().Children(func() {
						w := float32(clamped) / 100.0 * 36.0
						if w > 0.5 {
							ui.Box(c).Width(w).Height(4).Radius(999).Background(toneCol)
						}
					})
					ui.Text(c, fmt.Sprintf("%d%%", clamped)).FontSize(11.5).FontWeight(600).
						FontFeatures("tnum").TextColor(toneCol).SingleLine()
				})
			} else if msgText != "" {
				dividerDot(c, p)
				ui.Text(c, truncateInline(msgText, 48)).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			}
			if clk := formatResetClock(resetsAt); clk != "" {
				resetText := "resets " + clk
				if zh {
					resetText = clk + " 重置"
				}
				dividerDot(c, p)
				ui.Text(c, resetText).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
			}
		})
		return

	case "hook", "guardian":
		running := isRunActive && (strings.EqualFold(e.Status, "inProgress") || strings.EqualFold(e.Status, "running"))
		failed := strings.EqualFold(e.Status, "failed")
		ic := lucide.Webhook()
		icCol := p.IconMuted
		label := ""
		if titleKey == "hook" {
			evName := jsonStringField(obj, "eventName")
			handler := jsonStringField(obj, "handlerType")
			durMs := jsonInt64Field(obj, "durationMs")
			label = "Hook"
			if evName != "" {
				label += " · " + evName
			} else if handler != "" {
				label += " · " + handler
			}
			if running {
				label += " · " + s.tr("Running")
			} else if failed {
				label += " · " + s.tr("Failed")
				icCol = p.Danger
			} else if durMs > 0 {
				label += fmt.Sprintf(" · %dms", durMs)
			}
		} else {
			ic = lucide.ShieldCheck()
			risk := jsonStringField(obj, "riskLevel")
			label = s.tr("Auto safety review")
			if running {
				label += " · " + s.tr("Reviewing…")
				icCol = p.Accent
			} else if failed {
				ic = lucide.ShieldAlert()
				icCol = p.Danger
				label += " · " + s.tr("Blocked")
			} else {
				icCol = p.Success
				label += " · " + s.tr("Approved")
			}
			if risk != "" {
				label += " (" + risk + ")"
			}
		}
		s.expandableQuietEventRow(c, p, v, "ev-"+e.ID, ic, icCol, label, msgText, running)
		return

	case "status":
		stVal := strings.ToLower(jsonStringField(obj, "status"))
		label := msgText
		running := isRunActive && strings.EqualFold(e.Status, "inProgress")
		if stVal == "compacting" {
			label = s.tr("Compacting context…")
		}
		if label == "" {
			return
		}
		s.centeredEventDivider(c, p, "ev-st-"+e.ID, func() {
			if running {
				sp := ui.Icon(c, lucide.LoaderCircle()).FontSize(12).TextColor(p.TextMuted).Shrink(0)
				sp.Rotate(sp.Loop("st-spin", 1100*time.Millisecond, ui.Linear) * 360)
				display.Text(c, label, display.TextProps{FontSize: 11.5, Type: display.TextSecondary, Rows: 1, Shiny: true}).Ellipsis("…").MinWidth(0).Shrink(1)
			} else {
				ui.Icon(c, lucide.Sparkles()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, label).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			}
		})
		return
	}

	// Diagnostics: retry, warning, auth, error, interrupt — centered backdrop pill matching handoff dividers
	ic := lucide.TriangleAlert()
	toneCol := p.Warning
	label := s.tr("Warning")
	spinIcon := false
	isErrTone := false
	switch titleKey {
	case "retry":
		ic = lucide.RefreshCw()
		label = s.tr("Retrying request")
		spinIcon = isRunActive
	case "auth":
		ic = lucide.KeyRound()
		label = s.tr("Authentication")
		if strings.EqualFold(e.Status, "failed") {
			isErrTone = true
		}
	case "error", "interrupt":
		ic = lucide.CircleAlert()
		isErrTone = true
		if titleKey == "interrupt" {
			label = s.tr("Interrupt")
		} else {
			label = s.tr("Runtime error")
		}
	default:
		if strings.TrimSpace(e.Title) != "" && titleKey != "warning" {
			label = s.tr(e.Title)
		}
		if strings.EqualFold(e.Status, "failed") {
			ic = lucide.CircleAlert()
			isErrTone = true
		}
	}
	titleCol := p.Text
	if isErrTone {
		toneCol = p.Danger
		titleCol = p.Danger
	}
	if msgText == "" {
		return
	}

	isMultiLine := strings.Contains(msgText, "\n") || resultDisplayWidth(msgText) > 76
	if !isMultiLine {
		s.centeredEventDivider(c, p, "diag-"+e.ID, func() {
			iconEl := ui.Icon(c, ic).FontSize(12).TextColor(toneCol).Shrink(0)
			if spinIcon {
				iconEl.Rotate(iconEl.Loop("diag-spin", 1100*time.Millisecond, ui.Linear) * 360)
			}
			ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(titleCol).SingleLine().Shrink(0)
			dividerDot(c, p)
			ui.Text(c, msgText).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
		})
		return
	}

	s.expandableCenteredEventDivider(c, p, v, "diag:"+e.ID, ic, toneCol, spinIcon, label, titleCol, msgText)
}

func (s *desktop) expandableQuietEventRow(c *ui.Context, p palette, v *sessionView, key string, ic *ui.SVG, icCol ui.Color, label, detail string, running bool) {
	hasDetail := strings.TrimSpace(detail) != ""
	acc := ui.AccordionBase(c.Key(key + "/acc"))
	openPtr := syncDisclosureState(acc.Root, v.expanded, key)
	acc.Root.FillWidth().Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()
		tr := sec.Trigger.AlignSelf(ui.Start).MaxWidth(720).Height(25).Padding(0, 6, 0, 2).
			Gap(6).Radius(6).AlignItems(ui.Center).Transition(p.Transition)
		if hasDetail {
			tr.Cursor(ui.CursorPointer)
			if tr.Hovered() {
				tr.Background(p.SurfaceHover.Alpha(0.60))
			}
		} else {
			tr.Disabled(true)
		}
		tr.Children(func() {
			if running {
				sp := ui.Icon(c, lucide.LoaderCircle()).FontSize(12.5).TextColor(icCol).Shrink(0)
				sp.Rotate(sp.Loop("qev-spin", 1100*time.Millisecond, ui.Linear) * 360)
				display.Text(c, label, display.TextProps{FontSize: 12, Type: display.TextSecondary, Rows: 1, Shiny: true}).Ellipsis("…").MinWidth(0)
			} else {
				ui.Icon(c, ic).FontSize(12.5).TextColor(icCol).Shrink(0)
				ui.Text(c, label).FontSize(12).FontWeight(480).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
			}
			if hasDetail {
				ui.Icon(c, lucide.ChevronRight()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
			}
		})
		if hasDetail {
			panel := sec.Panel(func() {
				ui.Box(c).FillWidth().MaxWidth(680).Margin(3, 0, 4, 18).Padding(7, 10).Radius(8).
					Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
					ui.Text(c, detail).Font("monospace").FontSize(11.5).LineHeight(1.46).TextColor(p.TextMuted).Selectable()
				})
			})
			if panel != (ui.Element{}) {
				panel.Opacity(prog)
			}
		}
	})
}

type userInputOption struct {
	Label       string `json:"label"`
	Description string `json:"description"`
}

type userInputQuestion struct {
	ID       string            `json:"id"`
	Header   string            `json:"header"`
	Question string            `json:"question"`
	IsOther  bool              `json:"isOther"`
	IsSecret bool              `json:"isSecret"`
	Options  []userInputOption `json:"options"`
}

type userInputDraftState struct {
	selected map[string]string
	custom   map[string]string
}

// userInputApprovalCard renders an interactive multi-question form for Codex's
// `item/tool/requestUserInput` server request.
func (s *desktop) userInputApprovalCard(c *ui.Context, p palette, a domain.Approval) {
	var body struct {
		Questions []userInputQuestion `json:"questions"`
	}
	_ = json.Unmarshal([]byte(a.Summary), &body)

	cardRad := float32(12)
	cardBg := p.SurfaceRaised
	cardBd := p.Accent.Alpha(0.38)
	if p.Nebula {
		cardRad = 14
		cardBg = p.Surface
		cardBd = p.Accent.Alpha(0.45)
	}
	card := ui.Column(c.Key("user-input-"+a.ID)).FillWidth().Padding(14, 16).Radius(cardRad).Gap(10).
		Background(cardBg).Border(1, cardBd)
	if !p.Dark {
		card.Shadow(0, 4, 16, 0, p.Shadow)
	}
	draft := ui.Local(card, "draft", func() userInputDraftState {
		return userInputDraftState{
			selected: make(map[string]string, len(body.Questions)),
			custom:   make(map[string]string, len(body.Questions)),
		}
	})

	card.Children(func() {
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, lucide.CircleHelp()).FontSize(16).TextColor(p.Accent).Shrink(0)
			ui.Text(c, s.tr("Input requested")).FontSize(13.5).FontWeight(640).TextColor(p.Text)
			if len(body.Questions) > 0 {
				ui.Text(c, fmt.Sprintf("· %s 1 / %d", s.tr("Question"), len(body.Questions))).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle)
			} else {
				display.Tag(c, s.tr("Question"), display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
			}
			ui.Spacer(c)
			if !a.ExpiresAt.IsZero() {
				ui.Text(c, a.ExpiresAt.Local().Format("15:04:05")).Font("monospace").FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted)
			}
		})

		if len(body.Questions) == 0 {
			ui.Text(c, a.Summary).FontSize(12.5).TextColor(p.TextMuted).Selectable()
		} else {
			ui.Column(c).FillWidth().Gap(10).Children(func() {
				for qi, q := range body.Questions {
					qid := q.ID
					if qid == "" {
						qid = fmt.Sprintf("q-%d", qi)
					}
					ui.Column(c.Key(fmt.Sprintf("uiq-%s-%d", a.ID, qi))).FillWidth().Gap(6).Children(func() {
						ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
							if q.Header != "" {
								ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
									Background(p.AccentSurface).Children(func() {
									ui.Text(c, q.Header).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
								})
							}
							ui.Text(c, q.Question).FontSize(12.5).FontWeight(560).TextColor(p.Text).MinWidth(0).Grow(1)
						})

						if len(q.Options) > 0 {
							ui.Column(c).FillWidth().Gap(4).Children(func() {
								for oi, opt := range q.Options {
									optLbl := opt.Label
									isSel := draft.selected[qid] == optLbl
									bg := p.Surface
									bd := p.Border
									if !p.Nebula {
										bg = p.Canvas
										bd = p.BorderSubtle
									}
									if isSel {
										bg = p.Accent.Alpha(0.09)
										bd = p.Accent.Alpha(0.55)
									}
									btn := ui.ButtonBase(c.Key(fmt.Sprintf("opt-%s-%d-%d", a.ID, qi, oi))).Label(optLbl).
										FillWidth().Padding(9, 11).Gap(9).Radius(10).AlignItems(ui.Center).Justify(ui.Start).
										Background(bg).Border(1, bd).Cursor(ui.CursorPointer).Transition(p.Transition)
									if !isSel && btn.Hovered() {
										btn.Background(p.SurfaceHover)
									}
									btn.Children(func() {
										if isSel {
											ui.Box(c).Size(15, 15).Radius(7.5).Center().Shrink(0).
												Background(p.Accent.Alpha(0.22)).Border(1.5, p.Accent).Children(func() {
												ui.Box(c).Size(6.5, 6.5).Radius(3.25).Background(p.Accent)
											})
										} else {
											ui.Box(c).Size(15, 15).Radius(7.5).Shrink(0).Border(1.5, p.BorderStrong)
										}
										ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
											ui.Text(c, optLbl).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
											if opt.Description != "" {
												ui.Text(c, opt.Description).FontSize(11.5).TextColor(p.TextMuted).MaxLines(2).Ellipsis("…")
											}
										})
									}).OnClick(func() {
										draft.selected[qid] = optLbl
										draft.custom[qid] = ""
									})
								}
							})
						}

						if q.IsOther || len(q.Options) == 0 {
							val := draft.custom[qid]
							ph := s.tr("Type your answer…")
							if len(q.Options) > 0 {
								ph = s.tr("Or type a custom answer…")
							}
							if q.IsSecret {
								field.InputPassword(c.Key(fmt.Sprintf("in-%s-%d", a.ID, qi)), &val, field.InputProps{
									Placeholder: ph,
									Size:        ltheme.Small,
								}).FillWidth()
							} else {
								field.Input(c.Key(fmt.Sprintf("in-%s-%d", a.ID, qi)), &val, field.InputProps{
									Placeholder: ph,
									Size:        ltheme.Small,
								}).FillWidth()
							}
							if val != draft.custom[qid] {
								draft.custom[qid] = val
								if strings.TrimSpace(val) != "" {
									draft.selected[qid] = ""
								}
							}
						}
					})
				}
			})
		}

		// Enable submit once at least one answer is filled (or no questions).
		canSubmit := len(body.Questions) == 0
		for qi, q := range body.Questions {
			qid := q.ID
			if qid == "" {
				qid = fmt.Sprintf("q-%d", qi)
			}
			if strings.TrimSpace(draft.selected[qid]) != "" || strings.TrimSpace(draft.custom[qid]) != "" {
				canSubmit = true
				break
			}
		}

		ui.Row(c).Gap(8).Justify(ui.End).Children(func() {
			onDecline := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil)
			}
			onSubmit := func() {
				ans := make(map[string][]string, len(body.Questions))
				for qi, q := range body.Questions {
					qid := q.ID
					if qid == "" {
						qid = fmt.Sprintf("q-%d", qi)
					}
					if cval := strings.TrimSpace(draft.custom[qid]); cval != "" {
						ans[qid] = []string{cval}
					} else if sval := strings.TrimSpace(draft.selected[qid]); sval != "" {
						ans[qid] = []string{sval}
					}
				}
				raw, _ := json.Marshal(ans)
				s.call("approval.decide", app.ApprovalParams{
					ID:       a.ID,
					Digest:   a.Digest,
					Decision: "answer:" + string(raw),
				}, nil, nil)
			}
			if p.Nebula {
				nebulaSecondaryButton(c, p, a.ID+"/decline", s.tr("Skip"), nil, 28, false, onDecline)
				nebulaGradientButton(c, p, a.ID+"/submit", s.tr("Submit answer"), lucide.SendHorizontal(), 28, !canSubmit, onSubmit)
			} else {
				lobeBtn(c, p, a.ID+"/decline", s.tr("Skip"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    lucide.X(),
				}).OnClick(onDecline)
				lobeBtn(c, p, a.ID+"/submit", s.tr("Submit answer"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Icon:     lucide.Check(),
					Disabled: !canSubmit,
				}).OnClick(onSubmit)
			}
		})
	})
}

// permissionsApprovalCard renders Codex's `item/permissions/requestApproval` card
// allowing the user to decline, grant for this turn, or grant for the session.
func (s *desktop) permissionsApprovalCard(c *ui.Context, p palette, a domain.Approval) {
	var body struct {
		Reason      string          `json:"reason"`
		Cwd         string          `json:"cwd"`
		Permissions json.RawMessage `json:"permissions"`
	}
	_ = json.Unmarshal([]byte(a.Summary), &body)
	detail := strings.TrimSpace(body.Reason)
	if body.Cwd != "" {
		if detail != "" {
			detail += "\n" + body.Cwd
		} else {
			detail = body.Cwd
		}
	}
	permPretty := strings.TrimSpace(string(body.Permissions))
	if permPretty != "" && permPretty != "null" && permPretty != "{}" {
		if detail != "" {
			detail += "\n" + permPretty
		} else {
			detail = permPretty
		}
	}
	if detail == "" {
		detail = a.Summary
	}

	permBg := p.WarningSurface
	permBd := p.Warning.Alpha(0.35)
	permRad := float32(12)
	if p.Nebula {
		permBg = p.Surface
		permBd = p.Warning.Alpha(0.42)
		permRad = 14
	}
	ui.Column(c.Key("perm-"+a.ID)).FillWidth().Padding(13, 15).Radius(permRad).Gap(10).
		Background(permBg).Border(1, permBd).Children(func() {
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, lucide.KeyRound()).FontSize(15).TextColor(p.Warning).Shrink(0)
			ui.Text(c, s.tr("Permission requested")).FontSize(13).FontWeight(640).TextColor(p.Text)
			ui.Spacer(c)
			if p.Nebula {
				nebulaStatusPill(c, s.tr("Waiting for review"), p.Warning)
			} else {
				display.Tag(c, s.tr("Permissions"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
				if !a.ExpiresAt.IsZero() {
					ui.Text(c, a.ExpiresAt.Local().Format("15:04:05")).Font("monospace").FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted)
				}
			}
		})

		ui.Scroll(c.Key("perm-detail-"+a.ID)).MaxHeight(100).FillWidth().Padding(8, 10).Radius(8).
			Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
			ui.Text(c, detail).Font("monospace").FontSize(11.5).LineHeight(1.45).TextColor(p.Text).Selectable()
		})

		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			onDecline := func() { s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil) }
			onSession := func() { s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "acceptForSession"}, nil, nil) }
			onTurn := func() { s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "accept"}, nil, nil) }
			if p.Nebula {
				nebulaSecondaryButton(c, p, a.ID+"/accept", s.tr("Allow for turn"), lucide.Check(), 28, false, onTurn)
				nebulaSecondaryButton(c, p, a.ID+"/session", s.tr("Allow for session"), lucide.ShieldCheck(), 28, false, onSession)
				ui.Spacer(c)
				nebulaDangerButton(c, p, a.ID+"/decline", s.tr("Decline"), lucide.X(), 28, false, false, onDecline)
			} else {
				ui.Spacer(c)
				lobeBtn(c, p, a.ID+"/decline", s.tr("Decline"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: lucide.X()}).OnClick(onDecline)
				lobeBtn(c, p, a.ID+"/session", s.tr("Allow for session"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: lucide.ShieldCheck()}).OnClick(onSession)
				lobeBtn(c, p, a.ID+"/accept", s.tr("Allow for turn"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: lucide.Check()}).OnClick(onTurn)
			}
		})
	})
}

func (s *desktop) approvalCard(c *ui.Context, p palette, a domain.Approval) {
	switch a.Method {
	case "item/tool/requestUserInput":
		s.userInputApprovalCard(c, p, a)
		return
	case "item/permissions/requestApproval":
		s.permissionsApprovalCard(c, p, a)
		return
	}

	methodLabel := s.tr("Shell")
	if a.Method == "item/fileChange/requestApproval" {
		methodLabel = s.tr("File changes")
	}
	apprBg := p.WarningSurface
	apprBd := p.Warning.Alpha(0.35)
	apprRad := float32(12)
	if p.Nebula {
		apprBg = p.Surface
		apprBd = p.Warning.Alpha(0.45)
		apprRad = 14
	}
	card := ui.Column(c.Key(a.ID)).FillWidth().Padding(13, 15).Radius(apprRad).Gap(10).
		Background(apprBg).Border(1, apprBd)
	if p.Nebula {
		card.Shadow(0, 0, 0, 3, p.Warning.Alpha(0.10))
	}
	card.Children(func() {
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, lucide.ShieldAlert()).FontSize(16).TextColor(p.Warning).Shrink(0)
			ui.Text(c, s.tr("Approval required")+" · "+methodLabel).FontSize(13.5).FontWeight(640).TextColor(p.Text)
			ui.Spacer(c)
			if !a.ExpiresAt.IsZero() {
				ui.Text(c, a.ExpiresAt.Local().Format("15:04:05")).Font("monospace").FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle)
			}
		})

		ui.Column(c).FillWidth().Padding(10, 12).Radius(9).Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
			ui.Text(c, a.Summary).Font("monospace").FontSize(12).LineHeight(1.5).TextColor(p.Text).Selectable()
		})

		if a.Method == "item/fileChange/requestApproval" {
			for _, entry := range s.session(a.ThreadID).history {
				if entry.ID == a.RunID+"/"+a.ItemID && entry.Text != "" {
					_, add, del := parseUnifiedDiffEditStats(entry.Text)
					if add > 0 || del > 0 {
						ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
							ui.Text(c, s.tr("Proposed diff")).FontSize(11.5).TextColor(p.TextMuted)
							animatedDiffStats(c, p, "appr-diff-"+a.ID, add, del, false)
						})
					}
					ui.Scroll(c.Key("proposed-diff-"+a.ID)).MaxHeight(120).FillWidth().Radius(8).
						Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
						code.Highlighter(c.Key("approval-hl-"+a.ID), entry.Text, code.HighlighterProps{
							Language: "diff",
							Variant:  code.Borderless,
							Wrap:     true,
							NoCopy:   true,
							FontSize: 11.5,
						})
					})
					break
				}
			}
		}

		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			onDecline := func() { s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil) }
			onSession := func() { s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "acceptForSession"}, nil, nil) }
			onOnce := func() { s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "accept"}, nil, nil) }
			if p.Nebula {
				nebulaGradientButton(c, p, a.ID+"/accept", s.tr("Allow once"), lucide.Check(), 30, false, onOnce)
				nebulaSecondaryButton(c, p, a.ID+"/session", s.tr("Allow for session"), lucide.ShieldCheck(), 30, false, onSession)
				ui.Spacer(c)
				nebulaDangerButton(c, p, a.ID+"/decline", s.tr("Decline"), lucide.X(), 30, false, false, onDecline)
			} else {
				ui.Spacer(c)
				lobeBtn(c, p, a.ID+"/decline", s.tr("Decline"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: lucide.X()}).OnClick(onDecline)
				lobeBtn(c, p, a.ID+"/session", s.tr("Allow for session"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: lucide.ShieldCheck()}).OnClick(onSession)
				lobeBtn(c, p, a.ID+"/accept", s.tr("Allow once"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: lucide.Check()}).OnClick(onOnce)
			}
		})
	})
}
