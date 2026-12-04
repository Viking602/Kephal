package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/field"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"

	"kephal/internal/app"
	"kephal/internal/domain"
)

type parsedPlanStep struct {
	Step   string `json:"step"`
	Title  string `json:"title,omitempty"`
	Text   string `json:"text,omitempty"`
	Status string `json:"status"`
}

func (s parsedPlanStep) label() string {
	for _, v := range []string{s.Step, s.Title, s.Text} {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

func normalizeUIPlanStepStatus(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "completed", "done", "finished", "success":
		return "completed"
	case "inprogress", "in_progress", "running", "active":
		return "inProgress"
	case "failed", "error":
		return "failed"
	case "skipped", "skip", "cancelled", "canceled":
		return "skipped"
	default:
		return "pending"
	}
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
	normalizeSteps := func(in []parsedPlanStep) []parsedPlanStep {
		out := make([]parsedPlanStep, 0, len(in))
		for _, it := range in {
			lbl := it.label()
			if lbl == "" {
				continue
			}
			out = append(out, parsedPlanStep{
				Step:   lbl,
				Status: normalizeUIPlanStepStatus(it.Status),
			})
		}
		return out
	}
	if strings.HasPrefix(trimmed, "[") {
		var direct []parsedPlanStep
		if err := json.Unmarshal([]byte(trimmed), &direct); err == nil {
			if steps := normalizeSteps(direct); len(steps) > 0 {
				return parsedPlan{Steps: steps}
			}
		}
	}
	if strings.HasPrefix(trimmed, "{") {
		var body struct {
			Explanation string           `json:"explanation"`
			Steps       []parsedPlanStep `json:"steps"`
			Plan        []parsedPlanStep `json:"plan"`
			Entries     []struct {
				Content string `json:"content"`
				Title   string `json:"title"`
				Step    string `json:"step"`
				Status  string `json:"status"`
			} `json:"entries"`
			Todos []struct {
				Content    string `json:"content"`
				ActiveForm string `json:"activeForm"`
				Status     string `json:"status"`
			} `json:"todos"`
		}
		if err := json.Unmarshal([]byte(trimmed), &body); err == nil {
			var rawSteps []parsedPlanStep
			switch {
			case len(body.Steps) > 0:
				rawSteps = body.Steps
			case len(body.Plan) > 0:
				rawSteps = body.Plan
			case len(body.Entries) > 0:
				for _, e := range body.Entries {
					rawSteps = append(rawSteps, parsedPlanStep{Step: e.Step, Title: e.Title, Text: e.Content, Status: e.Status})
				}
			case len(body.Todos) > 0:
				for _, td := range body.Todos {
					rawSteps = append(rawSteps, parsedPlanStep{Step: td.Content, Title: td.ActiveForm, Status: td.Status})
				}
			}
			steps := normalizeSteps(rawSteps)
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

// planCard renders a unified frosted-glass collapsible execution plan card in the timeline
// for Codex (`turn/plan/updated`, `item/plan/delta`), Claude Code (`TodoWrite`), and AGY (`update_steps`, `plan`).
func (s *desktop) planCard(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry, isRunActive bool) {
	plan := parsePlanEntry(e.Text)
	if len(plan.Steps) == 0 && plan.Explanation == "" && plan.Markdown == "" {
		return
	}

	doneCount, activeCount, failedCount, skippedCount := 0, 0, 0, 0
	for _, st := range plan.Steps {
		switch normalizeUIPlanStepStatus(st.Status) {
		case "completed":
			doneCount++
		case "inProgress":
			activeCount++
		case "failed":
			failedCount++
		case "skipped":
			skippedCount++
		}
	}
	totalSteps := len(plan.Steps)
	allDone := totalSteps > 0 && failedCount == 0 && doneCount+skippedCount == totalSteps
	isLive := isRunActive && e.Status != "completed" && e.Status != "failed" && e.Status != "interrupted" && !allDone

	activeStep := ""
	for _, st := range plan.Steps {
		if normalizeUIPlanStepStatus(st.Status) == "inProgress" {
			activeStep = strings.TrimSpace(st.Step)
			break
		}
	}
	if activeStep != "" && activeCount > 1 {
		if s.isZH() {
			activeStep = fmt.Sprintf("%s (+%d 并行)", activeStep, activeCount-1)
		} else {
			activeStep = fmt.Sprintf("%s (+%d parallel)", activeStep, activeCount-1)
		}
	}
	if activeStep == "" {
		if failedCount > 0 {
			for _, st := range plan.Steps {
				if normalizeUIPlanStepStatus(st.Status) == "failed" {
					activeStep = strings.TrimSpace(st.Step)
					break
				}
			}
		} else if allDone {
			activeStep = s.tr("All steps completed")
		} else {
			for _, st := range plan.Steps {
				ns := normalizeUIPlanStepStatus(st.Status)
				if ns != "completed" && ns != "skipped" {
					activeStep = strings.TrimSpace(st.Step)
					break
				}
			}
		}
	}

	tileCol := p.Accent
	if failedCount > 0 {
		tileCol = p.Danger
	} else if allDone {
		tileCol = p.Success
	}
	tileBg := tileCol.Alpha(0.11)
	tileBorder := tileCol.Alpha(0.24)
	if p.Dark {
		tileBg = tileCol.Alpha(0.18)
		tileBorder = tileCol.Alpha(0.30)
	}

	// Start collapsed by default in the timeline; remember explicit user expand/collapse in v.expanded.
	expKey := "plan:" + e.ID
	acc := ui.AccordionBase(c.Key("plan-acc-" + e.ID))
	openPtr := syncDisclosureState(acc.Root, v.expanded, expKey)

	card := acc.Root.FillWidth().MaxWidth(760).Radius(12).
		Material(settingsGlassCardMaterial(p)).
		Border(1, settingsGlassCardBorder(p)).
		Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Clip()
	card.Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()

		title := s.tr("Execution plan")
		if totalSteps == 0 && plan.Markdown != "" {
			title = s.tr("Implementation plan")
		}
		tr := sec.Trigger.Label(title).FillWidth().Height(38).Padding(0, 11).Gap(8).
			AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
		if tr.Hovered() {
			tr.Background(settingsGlassHoverBg(p))
		}
		tr.Children(func() {
			ui.Box(c).Size(22, 22).Radius(6.5).Center().Shrink(0).
				Background(tileBg).Border(1, tileBorder).Children(func() {
				ui.Icon(c, kubai.ListChecks()).FontSize(12.5).TextColor(tileCol)
			})
			ui.Text(c, title).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Shrink(0)

			if totalSteps > 0 {
				planProgressBadges(c, p, "", doneCount, totalSteps, failedCount, skippedCount, allDone, s.isZH())
			} else if isLive {
				ui.Row(c).Height(20).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.22)).Children(func() {
					ui.Text(c, s.tr("Drafting…")).FontSize(10.5).FontWeight(550).TextColor(p.Accent).SingleLine()
				})
			}

			if !*openPtr && activeStep != "" {
				ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				ui.Text(c, activeStep).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			} else {
				ui.Spacer(c)
			}

			planExpandTogglePill(c, p, *openPtr, prog, tr.Hovered(), s.tr)
		})

		panel := sec.Panel(func() {
			ui.Box(c).FillWidth().Height(1).Margin(0, 12).Background(p.BorderSubtle.Alpha(0.55))
			ui.Column(c).FillWidth().Padding(6, 12, 10, 12).Gap(6).Children(func() {
				if plan.Explanation != "" {
					ui.Text(c, plan.Explanation).FontSize(12).LineHeight(1.48).TextColor(p.TextMuted).Padding(2, 10, 2, 10).Selectable()
				}
				if totalSteps > 0 {
					renderPlanStepRail(c, p, "plan-step-"+e.ID, plan.Steps, s.tr)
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
		panel.Transition(motion.Collapse())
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

func (s *desktop) centeredEventDivider(c *ui.Context, p palette, key string, content func()) ui.Element {
	return ui.Row(c.Key(key)).FillWidth().AlignItems(ui.Center).Gap(10).Padding(4, 0).Children(func() {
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
				if spinIcon {
					paintSpinningIcon(c, key+"/spin", ic, 12, 12, icCol, 1100*time.Millisecond, c.Preferences().ReduceMotion || s.prefs.ReduceMotion)
				} else {
					ui.Icon(c, ic).FontSize(12).TextColor(icCol).Shrink(0)
				}
				ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(titleCol).SingleLine().Shrink(0)
				dividerDot(c, p)
				ui.Text(c, preview).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
				ui.Icon(c, kubai.ChevronRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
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
					ui.Scroll(c.Key("body-"+key)).MaxHeight(140).FillWidth().Padding(6, scrollbarGutter, 6, 9).ScrollbarInsets(2, 0, 2, 0).Radius(7).
						Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
						ui.Text(c, fullText).Font(p.CodeFont).FontSize(11.5).LineHeight(1.48).TextColor(p.TextMuted).Selectable()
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
	case "compact", "checkpoint", "review_mode", "mode":
		var ic *ui.SVG
		var text string
		switch titleKey {
		case "compact":
			ic = kubai.Minimize2()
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
			ic = kubai.Sparkles()
			text = s.tr("Checkpoint saved")
			if msgText != "" && msgText != "auto" {
				text += " · " + truncateInline(msgText, 48)
			}
		case "review_mode":
			ic = kubai.Eye()
			mode := strings.ToLower(jsonStringField(obj, "mode"))
			if mode == "exited" {
				text = s.tr("Exited review mode")
			} else {
				text = s.tr("Entered review mode")
			}
			if rev := jsonStringField(obj, "review"); rev != "" {
				text += " · " + truncateInline(rev, 42)
			}
		case "mode":
			ic = kubai.SlidersHorizontal()
			mode := strings.TrimSpace(jsonStringField(obj, "mode"))
			text = s.tr("Mode switched")
			if mode != "" {
				text += " · " + mode
			} else if msgText != "" {
				text += " · " + truncateInline(msgText, 42)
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
					ui.Icon(c, kubai.ArrowRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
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
				ui.Icon(c, kubai.Shuffle()).FontSize(12).TextColor(p.Info).Shrink(0)
			}
			ui.Text(c, s.tr("Model rerouted")).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Shrink(0)
			if reason != "" {
				dividerDot(c, p)
				ui.Text(c, reason).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			}
		})
		return

	case "async_user_input":
		qs, ok := parseAsyncUserInputEvent(e)
		if !ok {
			return
		}
		preview := ""
		if len(qs) > 0 {
			preview = truncateInline(strings.TrimSpace(qs[0].Question), 56)
		}
		s.centeredEventDivider(c, p, "ev-async-ask-"+e.ID, func() {
			ui.Icon(c, kubai.CircleHelp()).FontSize(12).TextColor(p.Accent).Shrink(0)
			ui.Text(c, s.tr("Async question")).FontSize(11.5).FontWeight(580).TextColor(p.Text).SingleLine().Shrink(0)
			if len(qs) > 1 {
				dividerDot(c, p)
				ui.Text(c, fmt.Sprintf("%d", len(qs))).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
			}
			if preview != "" {
				dividerDot(c, p)
				ui.Text(c, preview).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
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
		divider := s.centeredEventDivider(c, p, "ev-rl-"+e.ID, func() {
			ui.Icon(c, kubai.Gauge()).FontSize(12).TextColor(toneCol).Shrink(0)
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
		if v != nil {
			reduceMotion := s.reduceMotion(c) || s.themeWave.active || v.snapStreamOnEnter
			progress, _ := s.messageAppear(c, e.ID, v.liveArrived[e.ID] && !reduceMotion, reduceMotion)
			delete(v.liveArrived, e.ID)
			if progress < 1 {
				divider.Opacity(progress).Translate(0, (1-progress)*6)
			}
		}
		return

	case "hook":
		hk := parseHookEntry(e)
		stage := hookStageLabel(hk.eventName, hk.handler, zh)
		if hk.failed {
			label := "Hook failed"
			if zh {
				label = "钩子执行失败"
			}
			if hk.blocked {
				label = "Hook blocked"
				if zh {
					label = "钩子拦截"
				}
			}
			if stage != "" {
				label += " · " + stage
			}
			detail := hk.message
			if detail == "" {
				detail = s.tr("Failed")
			}
			if !strings.Contains(detail, "\n") && resultDisplayWidth(detail) <= 72 {
				s.centeredEventDivider(c, p, "ev-hook-err-"+e.ID, func() {
					ui.Icon(c, kubai.Zap()).FontSize(12).TextColor(p.Danger).Shrink(0)
					ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(p.Danger).SingleLine().Shrink(0)
					dividerDot(c, p)
					ui.Text(c, detail).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
				})
			} else {
				s.expandableCenteredEventDivider(c, p, v, "ev-hook-err:"+e.ID, kubai.Zap(), p.Danger, false, label, p.Danger, detail)
			}
			return
		}
		s.hookGroupDivider(c, p, timelineRow{key: "ev-" + e.ID, hooks: []domain.Entry{e}, isLive: isRunActive})
		return

	case "guardian":
		running := isRunActive && (strings.EqualFold(e.Status, "inProgress") || strings.EqualFold(e.Status, "running"))
		failed := strings.EqualFold(e.Status, "failed")
		ic := kubai.ShieldCheck()
		icCol := p.Success
		risk := jsonStringField(obj, "riskLevel")
		label := s.tr("Auto safety review")
		if running {
			label += " · " + s.tr("Reviewing…")
			icCol = p.Accent
		} else if failed {
			ic = kubai.ShieldAlert()
			icCol = p.Danger
			label += " · " + s.tr("Blocked")
		} else {
			label += " · " + s.tr("Approved")
		}
		if risk != "" {
			label += " (" + risk + ")"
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
			rm := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
			if running {
				paintSpinningIcon(c, "st-spin-"+e.ID, kubai.LoaderCircle(), 12, 12, p.TextMuted, 1100*time.Millisecond, rm)
				liveText(c, "ev-st-lbl-"+e.ID, label, true, rm).
					FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			} else {
				ui.Icon(c, kubai.Sparkles()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, label).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			}
		})
		return
	}

	// Diagnostics: retry, warning, auth, error, interrupt — centered backdrop pill matching handoff dividers
	ic := kubai.TriangleAlert()
	toneCol := p.Warning
	label := s.tr("Warning")
	spinIcon := false
	isErrTone := false
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	switch titleKey {
	case "retry":
		switch strings.ToLower(strings.TrimSpace(e.Status)) {
		case "completed":
			ic = kubai.Check()
			toneCol = p.Success
			label = s.tr("Recovered on retry")
		case "failed":
			ic = kubai.CircleAlert()
			isErrTone = true
			label = s.tr("Auto-retry failed")
		case "cancelled", "interrupted":
			ic = kubai.CirclePause()
			toneCol = p.TextMuted
			label = s.tr("Auto-retry stopped")
		default:
			ic = kubai.RefreshCw()
			label = s.tr("Retrying request")
			spinIcon = isRunActive && !reduceMotion
		}
	case "auth":
		ic = kubai.KeyRound()
		label = s.tr("Authentication")
		if strings.EqualFold(e.Status, "failed") {
			isErrTone = true
		}
	case "error", "interrupt":
		ic = kubai.CircleAlert()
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
			ic = kubai.CircleAlert()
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
			if spinIcon {
				paintSpinningIcon(c, "diag-spin-"+e.ID, ic, 12, 12, toneCol, 1100*time.Millisecond, reduceMotion)
			} else {
				ui.Icon(c, ic).FontSize(12).TextColor(toneCol).Shrink(0)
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
			rm := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
			if running {
				paintSpinningIcon(c, key+"/qev-spin", kubai.LoaderCircle(), 13, 12.5, icCol, 1100*time.Millisecond, rm)
				liveText(c, key+"/live-lbl", label, true, rm).
					FontSize(12).FontWeight(480).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
			} else {
				ui.Icon(c, ic).FontSize(12.5).TextColor(icCol).Shrink(0)
				ui.Text(c, label).FontSize(12).FontWeight(480).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
			}
			if hasDetail {
				ui.Icon(c, kubai.ChevronRight()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
			}
		})
		if hasDetail {
			panel := sec.Panel(func() {
				ui.Box(c).FillWidth().MaxWidth(680).Margin(3, 0, 4, 18).Padding(7, 10).Radius(8).
					Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
					ui.Text(c, detail).Font(p.CodeFont).FontSize(11.5).LineHeight(1.46).TextColor(p.TextMuted).Selectable()
				})
			})
			if panel != (ui.Element{}) {
				panel.Opacity(prog)
			}
		}
	})
}

type parsedHookEvent struct {
	eventName  string
	handler    string
	durationMs int64
	message    string
	running    bool
	failed     bool
	blocked    bool
}

type hookStageSummary struct {
	key     string
	rawName string
	label   string
	count   int
	failed  int
	running int
	totalMs int64
	notes   []hookNoteItem
}

type hookNoteItem struct {
	text   string
	failed bool
}

func isHookEntry(e domain.Entry) bool {
	return e.Kind == "event" && strings.EqualFold(strings.TrimSpace(e.Title), "hook")
}

func isHookFailed(e domain.Entry) bool {
	return parseHookEntry(e).failed
}

func parseHookEntry(e domain.Entry) parsedHookEvent {
	obj, trailing := splitLeadingJSONObject(e.Text)
	stLow := strings.ToLower(strings.TrimSpace(e.Status))
	jsonSt := strings.ToLower(strings.TrimSpace(jsonStringField(obj, "status")))
	blocked := stLow == "blocked" || jsonSt == "blocked"
	failed := blocked || stLow == "failed" || stLow == "error" || jsonSt == "failed" || jsonSt == "error"
	running := !failed && (stLow == "inprogress" || stLow == "running" || jsonSt == "running")
	return parsedHookEvent{
		eventName:  strings.TrimSpace(jsonStringField(obj, "eventName")),
		handler:    strings.TrimSpace(jsonStringField(obj, "handlerType")),
		durationMs: jsonInt64Field(obj, "durationMs"),
		message:    strings.TrimSpace(runtimeEventMessage(obj, trailing)),
		running:    running,
		failed:     failed,
		blocked:    blocked,
	}
}

func hookStageLabel(eventName, handler string, zh bool) string {
	norm := strings.ToLower(strings.NewReplacer("_", "", "-", "", " ", "").Replace(strings.TrimSpace(eventName)))
	switch norm {
	case "sessionstart":
		if zh {
			return "会话启动"
		}
		return "Session start"
	case "sessionend":
		if zh {
			return "会话结束"
		}
		return "Session end"
	case "userpromptsubmit":
		if zh {
			return "提交提示"
		}
		return "Prompt submit"
	case "pretooluse":
		if zh {
			return "工具调用前"
		}
		return "Pre-tool"
	case "posttooluse":
		if zh {
			return "工具调用后"
		}
		return "Post-tool"
	case "posttoolusefailure":
		if zh {
			return "工具失败后"
		}
		return "Post-tool failure"
	case "stop":
		if zh {
			return "轮次结束"
		}
		return "Turn stop"
	case "subagentstart":
		if zh {
			return "子智能体启动"
		}
		return "Subagent start"
	case "subagentstop":
		if zh {
			return "子智能体结束"
		}
		return "Subagent stop"
	case "precompact":
		if zh {
			return "上下文压缩前"
		}
		return "Pre-compact"
	case "notification":
		if zh {
			return "通知"
		}
		return "Notification"
	case "permissionrequest":
		if zh {
			return "权限请求"
		}
		return "Permission request"
	}
	if strings.TrimSpace(eventName) != "" {
		return strings.TrimSpace(eventName)
	}
	if strings.TrimSpace(handler) != "" {
		return strings.TrimSpace(handler)
	}
	if zh {
		return "钩子"
	}
	return "Hook"
}

func formatHookDuration(ms int64) string {
	if ms <= 0 {
		return ""
	}
	if ms < 1000 {
		return fmt.Sprintf("%dms", ms)
	}
	return fmt.Sprintf("%.1fs", float64(ms)/1000.0)
}

func summarizeHookStages(entries []domain.Entry, zh bool) (stages []hookStageSummary, total, failed, running int, totalMs int64) {
	byKey := make(map[string]int, 6)
	for _, e := range entries {
		hk := parseHookEntry(e)
		total++
		if hk.failed {
			failed++
		} else if hk.running {
			running++
		}
		if hk.durationMs > 0 {
			totalMs += hk.durationMs
		}
		rawName := hk.eventName
		if rawName == "" {
			rawName = hk.handler
		}
		key := strings.ToLower(strings.TrimSpace(rawName))
		if key == "" {
			key = "hook"
		}
		idx, ok := byKey[key]
		if !ok {
			idx = len(stages)
			byKey[key] = idx
			stages = append(stages, hookStageSummary{
				key:     key,
				rawName: rawName,
				label:   hookStageLabel(hk.eventName, hk.handler, zh),
			})
		}
		st := &stages[idx]
		st.count++
		if hk.failed {
			st.failed++
		} else if hk.running {
			st.running++
		}
		if hk.durationMs > 0 {
			st.totalMs += hk.durationMs
		}
		if hk.message != "" {
			dup := false
			for _, n := range st.notes {
				if n.text == hk.message && n.failed == hk.failed {
					dup = true
					break
				}
			}
			if !dup {
				st.notes = append(st.notes, hookNoteItem{text: hk.message, failed: hk.failed})
			}
		}
	}
	return stages, total, failed, running, totalMs
}

type turnHooksPopoverState struct {
	open bool
}

// turnHooks renders an ultra-quiet turn-level hook badge alongside turnWarnings,
// opening a grouped Nebula Glass Hook Inspector popover on click (zero timeline spam).
func (s *desktop) turnHooks(c *ui.Context, p palette, key string, entries []domain.Entry, isLive bool) {
	if len(entries) == 0 {
		return
	}
	zh := s.isZH()
	stages, total, failed, running, totalMs := summarizeHookStages(entries, zh)
	active := isLive && running > 0
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	label := fmt.Sprintf("Hooks (%d)", total)
	if zh {
		label = fmt.Sprintf("钩子 (%d)", total)
	}
	btn := ui.ButtonBase(c.Key(key+"/hooks")).Label(label).
		Height(20).Padding(0, 5).Gap(3.5).Radius(6).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	state := ui.Local(btn, "hooks-pop", func() turnHooksPopoverState { return turnHooksPopoverState{} })
	if btn.Clicked() {
		state.open = !state.open
	}

	fg := p.TextSubtle.Alpha(0.78)
	if failed > 0 {
		fg = p.FailAccent
		btn.Background(p.Danger.Alpha(0.11))
		if btn.Hovered() || state.open {
			btn.Background(p.Danger.Alpha(0.18))
		}
	} else if active {
		fg = p.RunAccent
		if btn.Hovered() || state.open {
			btn.Background(p.SurfaceHover.Alpha(0.8))
		}
	} else if btn.Hovered() || state.open || btn.FocusVisible() {
		fg = p.TextMuted
		btn.Background(p.SurfaceHover.Alpha(0.75))
	}

	btn.Children(func() {
		if active && !reduceMotion {
			paintSpinningIcon(c, key+"/hk-spin", kubai.LoaderCircle(), 11, 11, fg, 1100*time.Millisecond, false)
		} else {
			ui.Icon(c, kubai.Zap()).Size(11, 11).FontSize(11).TextColor(fg).Shrink(0)
		}
		txt := fmt.Sprintf("%d", total)
		if failed > 0 {
			if zh {
				txt = fmt.Sprintf("%d 失败", failed)
			} else {
				txt = fmt.Sprintf("%d failed", failed)
			}
		}
		ui.Text(c, txt).FontSize(10.5).FontWeight(560).FontFeatures("tnum").TextColor(fg).SingleLine()
	})
	btn.Expanded(state.open)

	if !state.open {
		tip := fmt.Sprintf("%d hooks", total)
		if zh {
			tip = fmt.Sprintf("已执行 %d 个钩子", total)
		}
		if dur := formatHookDuration(totalMs); dur != "" {
			tip += " · " + dur
		}
		overlay.Tooltip(c, btn, tip, overlay.TooltipProps{})
	}

	s.renderHookInspectorPopover(c, p, key+"/hooks-pop", btn, &state.open, stages, total, failed, running, totalMs, isLive, zh)
}

// hookGroupDivider renders a single quiet centered divider for standalone hooks
// outside any turn (e.g., sessionStart hooks before the first prompt), clickable
// to open the grouped Hook Inspector popover.
func (s *desktop) hookGroupDivider(c *ui.Context, p palette, row timelineRow) {
	if len(row.hooks) == 0 {
		return
	}
	zh := s.isZH()
	stages, total, failed, running, totalMs := summarizeHookStages(row.hooks, zh)

	summary := ""
	if zh {
		summary = fmt.Sprintf("已执行 %d 个钩子", total)
		if len(stages) == 1 && stages[0].label != "" {
			summary = fmt.Sprintf("%s · %d 个钩子", stages[0].label, total)
		}
	} else {
		summary = fmt.Sprintf("%d hooks ran", total)
		if total == 1 {
			summary = "1 hook ran"
		}
		if len(stages) == 1 && stages[0].label != "" {
			summary = fmt.Sprintf("%s · %d", stages[0].label, total)
		}
	}
	if dur := formatHookDuration(totalMs); dur != "" {
		summary += " · " + dur
	}

	ui.Row(c.Key("hk-div-"+row.key)).FillWidth().Padding(4, 0).Gap(10).AlignItems(ui.Center).Children(func() {
		ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle)
		trigger := ui.ButtonBase(c.Key("hk-div-btn-"+row.key)).Label(summary).
			Height(22).Padding(0, 8).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		state := ui.Local(trigger, "hk-div-pop", func() turnHooksPopoverState { return turnHooksPopoverState{} })
		if trigger.Clicked() {
			state.open = !state.open
		}
		fg := p.TextMuted
		icCol := p.IconMuted
		if failed > 0 {
			fg = p.FailAccent
			icCol = p.FailAccent
			trigger.Background(p.Danger.Alpha(0.10))
		} else if trigger.Hovered() || state.open {
			trigger.Background(p.SurfaceHover.Alpha(0.75))
		}
		trigger.Children(func() {
			ui.Icon(c, kubai.Zap()).Size(11.5, 11.5).FontSize(11.5).TextColor(icCol).Shrink(0)
			ui.Text(c, summary).FontSize(11.5).FontWeight(500).FontFeatures("tnum").TextColor(fg).SingleLine()
			ui.Icon(c, kubai.ChevronDown()).Size(11, 11).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
		})
		trigger.Expanded(state.open)
		s.renderHookInspectorPopover(c, p, row.key+"/div-hooks-pop", trigger, &state.open, stages, total, failed, running, totalMs, row.isLive, zh)
		ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle)
	})
}

func (s *desktop) renderHookInspectorPopover(
	c *ui.Context,
	p palette,
	key string,
	anchor ui.Element,
	open *bool,
	stages []hookStageSummary,
	total, failed, running int,
	totalMs int64,
	isLive, zh bool,
) {
	unfinishedLabel, unfinishedColor := "Incomplete", p.TextSubtle
	if zh {
		unfinishedLabel = "未完成"
	}
	if isLive {
		unfinishedLabel, unfinishedColor = "Running", p.RunAccent
		if zh {
			unfinishedLabel = "运行中"
		}
	}
	ui.PopoverBase(c.Key(key), anchor, open, func(panel ui.Element) {
		width, height := c.Size()
		panel.AttachTo(anchor, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 6, 0).AttachedOrigin().
			Width(min(372, max(240, width-24))).Radius(14).Clip().
			Material(liquidPopoverMaterial(p, false)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 14, 34, 0, liquidGlassShadow(p)).Transition(s.upwardPopupTransition(c))

		ui.Column(c).FillWidth().Children(func() {
			// Popover header: summary count, aggregate duration, and status pill
			ui.Row(c).FillWidth().Padding(10, 12).Gap(7).AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				headerIcCol := p.Accent
				if failed > 0 {
					headerIcCol = p.FailAccent
				}
				ui.Icon(c, kubai.Zap()).Size(13, 13).FontSize(13).TextColor(headerIcCol).Shrink(0)
				hdrTitle := "Hooks"
				if zh {
					hdrTitle = "钩子执行记录"
				}
				ui.Text(c, hdrTitle).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()
				meta := fmt.Sprintf("%d", total)
				if zh {
					meta = fmt.Sprintf("%d 次", total)
				}
				if dur := formatHookDuration(totalMs); dur != "" {
					meta += " · " + dur
				}
				ui.Text(c, meta).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
				ui.Spacer(c)
				switch {
				case failed > 0:
					pillTxt := fmt.Sprintf("%d failed", failed)
					if zh {
						pillTxt = fmt.Sprintf("%d 失败", failed)
					}
					nebulaStatusPill(c, pillTxt, p.FailAccent)
				case running > 0:
					nebulaStatusPill(c, unfinishedLabel, unfinishedColor)
				default:
					pillTxt := "Passed"
					if zh {
						pillTxt = "全部通过"
					}
					nebulaStatusPill(c, pillTxt, p.OkText)
				}
			})

			// Grouped lifecycle stage list (4 concise stage rows instead of 16 raw spam rows)
			ui.Scroll(c.Key(key + "/list")).MaxHeight(min(300, max(120, height-100))).FillWidth().ScrollbarInsets(4, 0, 4, 0).Children(func() {
				ui.Column(c).FillWidth().Padding(6, scrollbarGutter, 8, 8).Gap(4).Children(func() {
					for _, st := range stages {
						dotCol := p.OkText
						if st.failed > 0 {
							dotCol = p.FailAccent
						} else if st.running > 0 {
							dotCol = unfinishedColor
						}
						rowBg := p.Surface
						if st.failed > 0 {
							rowBg = p.Danger.Alpha(0.08)
						}
						ui.Column(c).FillWidth().Padding(7, 10).Gap(5).Radius(8).
							Background(rowBg).Border(1, p.BorderSubtle).Children(func() {
							ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Children(func() {
								ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
								ui.Text(c, st.label).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
								if st.rawName != "" && !strings.EqualFold(st.rawName, st.label) {
									ui.Text(c, st.rawName).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
								}
								ui.Spacer(c)
								if st.count > 1 {
									ui.Row(c).Height(17).Padding(0, 5).Radius(5).AlignItems(ui.Center).Shrink(0).
										Background(p.SurfaceHover).Children(func() {
										ui.Text(c, fmt.Sprintf("×%d", st.count)).Font(p.CodeFont).FontFeatures("tnum").
											FontSize(10.5).FontWeight(580).TextColor(p.TextMuted).SingleLine()
									})
								}
								if dur := formatHookDuration(st.totalMs); dur != "" {
									ui.Text(c, dur).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
								}
							})
							for _, note := range st.notes {
								txtCol := p.TextMuted
								bgCol := p.CodeBg
								bdCol := p.CodeBorder
								if note.failed {
									txtCol = p.FailAccent
									bgCol = p.Danger.Alpha(0.08)
									bdCol = p.Danger.Alpha(0.24)
								}
								ui.Box(c).FillWidth().Padding(5, 8).Radius(6).Background(bgCol).Border(1, bdCol).Children(func() {
									ui.Text(c, note.text).Font(p.CodeFont).FontSize(11).LineHeight(1.4).TextColor(txtCol).Selectable()
								})
							}
						})
					}
				})
			})
		})
	})
}

type userInputOption struct {
	Label       string `json:"label"`
	Description string `json:"description"`
}

type userInputQuestion struct {
	ID            string            `json:"id"`
	Header        string            `json:"header"`
	Question      string            `json:"question"`
	IsOther       bool              `json:"isOther"`
	MultiSelect   bool              `json:"multiSelect"`
	MultiSelectSn bool              `json:"multi_select"`
	IsMultiSelect bool              `json:"is_multi_select"`
	IsSecret      bool              `json:"isSecret"`
	Options       []userInputOption `json:"options"`
}

func (q userInputQuestion) isMulti() bool {
	return q.MultiSelect || q.MultiSelectSn || q.IsMultiSelect
}

type userInputDraftState struct {
	step     int
	selected map[string]string
	multi    map[string]map[string]bool
	custom   map[string]string
}

func userInputQuestionID(q userInputQuestion, idx int) string {
	if q.ID != "" {
		return q.ID
	}
	return fmt.Sprintf("q-%d", idx)
}

func (d *userInputDraftState) hasAnswer(qid string, multi bool) bool {
	if strings.TrimSpace(d.custom[qid]) != "" {
		return true
	}
	if multi {
		for _, on := range d.multi[qid] {
			if on {
				return true
			}
		}
		return false
	}
	return strings.TrimSpace(d.selected[qid]) != ""
}

func buildUserInputAnswers(questions []userInputQuestion, draft *userInputDraftState) map[string][]string {
	ans := make(map[string][]string, len(questions))
	for qi, q := range questions {
		qid := userInputQuestionID(q, qi)
		if q.isMulti() {
			var vals []string
			chosen := draft.multi[qid]
			for _, opt := range q.Options {
				if chosen[opt.Label] {
					vals = append(vals, opt.Label)
				}
			}
			if cval := strings.TrimSpace(draft.custom[qid]); cval != "" {
				vals = append(vals, cval)
			}
			if len(vals) > 0 {
				ans[qid] = vals
			}
		} else if cval := strings.TrimSpace(draft.custom[qid]); cval != "" {
			ans[qid] = []string{cval}
		} else if sval := strings.TrimSpace(draft.selected[qid]); sval != "" {
			ans[qid] = []string{sval}
		}
	}
	return ans
}

type userInputSummaryBody struct {
	Questions        []userInputQuestion `json:"questions"`
	IsBlocking       *bool               `json:"isBlocking,omitempty"`
	AutoResolutionMs *uint64             `json:"autoResolutionMs,omitempty"`
}

func isNonBlockingUserInputApproval(a domain.Approval) bool {
	if a.Method != "item/tool/requestUserInput" || strings.TrimSpace(a.Summary) == "" {
		return false
	}
	var body userInputSummaryBody
	if err := json.Unmarshal([]byte(a.Summary), &body); err != nil {
		return false
	}
	return body.IsBlocking != nil && !*body.IsBlocking
}

func parseAsyncUserInputEvent(e domain.Entry) ([]userInputQuestion, bool) {
	if e.Kind != "event" || !strings.EqualFold(strings.TrimSpace(e.Title), "async_user_input") {
		return nil, false
	}
	var body userInputSummaryBody
	if err := json.Unmarshal([]byte(e.Text), &body); err != nil || len(body.Questions) == 0 {
		return nil, false
	}
	return body.Questions, true
}

// pendingAsyncUserInputEntries returns unanswered non-blocking async questions
// emitted after the latest user/steer message that have not been skipped locally.
func pendingAsyncUserInputEntries(v *sessionView) []domain.Entry {
	if v == nil || len(v.history) == 0 {
		return nil
	}
	var rev []domain.Entry
	for i := len(v.history) - 1; i >= 0; i-- {
		e := v.history[i]
		if e.Kind == "input" || e.Kind == "user" || e.Kind == "steer" {
			break
		}
		if _, ok := parseAsyncUserInputEvent(e); ok {
			if v.dismissedAsyncAsks != nil && v.dismissedAsyncAsks[e.ID] {
				continue
			}
			rev = append(rev, e)
		}
	}
	for l, r := 0, len(rev)-1; l < r; l, r = l+1, r-1 {
		rev[l], rev[r] = rev[r], rev[l]
	}
	return rev
}

func formatUserInputAnswersText(questions []userInputQuestion, ans map[string][]string) string {
	lines := make([]string, 0, len(questions))
	for qi, q := range questions {
		qid := userInputQuestionID(q, qi)
		vals := ans[qid]
		if len(vals) == 0 {
			continue
		}
		joined := strings.Join(vals, ", ")
		prompt := strings.TrimSpace(q.Question)
		if prompt == "" {
			prompt = strings.TrimSpace(q.Header)
		}
		if prompt != "" {
			lines = append(lines, prompt+": "+joined)
		} else {
			lines = append(lines, joined)
		}
	}
	if len(lines) <= 1 {
		return strings.Join(lines, "")
	}
	var b strings.Builder
	for i, ln := range lines {
		if i > 0 {
			b.WriteByte('\n')
		}
		b.WriteString("- ")
		b.WriteString(ln)
	}
	return b.String()
}

// userInputApprovalCard renders a step-by-step interactive question card for
// Codex's `item/tool/requestUserInput` (both blocking and `isBlocking: false`),
// the workspace MCP `ask_user`, AGY ACP questions, and Claude Code `AskUserQuestion`.
func (s *desktop) userInputApprovalCard(c *ui.Context, p palette, a domain.Approval) {
	var body userInputSummaryBody
	_ = json.Unmarshal([]byte(a.Summary), &body)
	nonBlocking := body.IsBlocking != nil && !*body.IsBlocking
	s.renderUserInputCard(c, p, a.ID, body.Questions, a.Summary, a.ExpiresAt, nonBlocking,
		func() {
			s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil)
		},
		func(ans map[string][]string) {
			raw, _ := json.Marshal(ans)
			s.call("approval.decide", app.ApprovalParams{
				ID:       a.ID,
				Digest:   a.Digest,
				Decision: "answer:" + string(raw),
			}, nil, nil)
		},
	)
}

// asyncUserInputCard renders a non-blocking interactive question card for Codex's
// `request_user_input_async` (`agentMessage` with `delivery: "async"` + `questions`)
// and submits answers via `run.steer` while the main turn is still running or `run.send`
// after turn completion.
func (s *desktop) asyncUserInputCard(c *ui.Context, p palette, t domain.Thread, v *sessionView, activeRun domain.Run, hasActive bool, e domain.Entry) {
	qs, ok := parseAsyncUserInputEvent(e)
	if !ok {
		return
	}
	dismiss := func() {
		if v.dismissedAsyncAsks == nil {
			v.dismissedAsyncAsks = make(map[string]bool)
		}
		v.dismissedAsyncAsks[e.ID] = true
	}
	s.renderUserInputCard(c, p, "async-"+e.ID, qs, "", time.Time{}, true, dismiss, func(ans map[string][]string) {
		reply := formatUserInputAnswersText(qs, ans)
		dismiss()
		if reply != "" {
			s.sendAsyncAskAnswer(t.ID, activeRun.ID, hasActive, reply)
		}
	})
}

func (s *desktop) renderUserInputCard(
	c *ui.Context,
	p palette,
	cardID string,
	questions []userInputQuestion,
	fallbackSummary string,
	expiresAt time.Time,
	nonBlocking bool,
	onDecline func(),
	onSubmitAnswers func(map[string][]string),
) {
	cardRad := float32(12)
	cardBg := p.SurfaceRaised
	cardBd := p.Accent.Alpha(0.38)
	if p.Nebula {
		cardRad = 14
		cardBg = p.Surface
		cardBd = p.Accent.Alpha(0.45)
	}
	card := ui.Column(c.Key("user-input-"+cardID)).FillWidth().Padding(14, 16).Radius(cardRad).Gap(10).
		Background(cardBg).Border(1, cardBd)
	if !p.Dark {
		card.Shadow(0, 4, 16, 0, p.Shadow)
	}
	draft := ui.Local(card, "draft", func() userInputDraftState {
		return userInputDraftState{
			selected: make(map[string]string, len(questions)),
			multi:    make(map[string]map[string]bool, len(questions)),
			custom:   make(map[string]string, len(questions)),
		}
	})
	if draft.selected == nil {
		draft.selected = make(map[string]string, len(questions))
	}
	if draft.multi == nil {
		draft.multi = make(map[string]map[string]bool, len(questions))
	}
	if draft.custom == nil {
		draft.custom = make(map[string]string, len(questions))
	}

	totalQ := len(questions)
	if totalQ > 0 {
		if draft.step < 0 {
			draft.step = 0
		} else if draft.step >= totalQ {
			draft.step = totalQ - 1
		}
	} else {
		draft.step = 0
	}

	answeredCount := 0
	for qi, q := range questions {
		if draft.hasAnswer(userInputQuestionID(q, qi), q.isMulti()) {
			answeredCount++
		}
	}

	isMultiQ := totalQ > 1
	isLast := totalQ <= 1 || draft.step >= totalQ-1
	curAnswered := totalQ == 0
	if totalQ > 0 {
		curQ := questions[draft.step]
		curAnswered = draft.hasAnswer(userInputQuestionID(curQ, draft.step), curQ.isMulti())
	}

	card.Children(func() {
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, kubai.CircleHelp()).FontSize(16).TextColor(p.Accent).Shrink(0)
			hdrTitle := s.tr("Input requested")
			if nonBlocking {
				hdrTitle = s.tr("Async question")
			}
			ui.Text(c, hdrTitle).FontSize(13.5).FontWeight(640).TextColor(p.Text)
			if isMultiQ {
				display.Tag(c, fmt.Sprintf("%d / %d", draft.step+1, totalQ), display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
				ui.Text(c, "· "+fmt.Sprintf(s.tr("%d / %d answered"), answeredCount, totalQ)).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle)
			} else if nonBlocking {
				display.Tag(c, s.tr("Non-blocking"), display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
			} else {
				display.Tag(c, s.tr("Question"), display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
			}
			ui.Spacer(c)
			if !expiresAt.IsZero() {
				ui.Text(c, expiresAt.Local().Format("15:04:05")).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted)
			}
		})
		if nonBlocking {
			ui.Text(c, s.tr("Agent keeps running in the background — reply anytime or skip.")).
				FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
		}

		if isMultiQ {
			ui.Row(c).FillWidth().Gap(4).AlignItems(ui.Center).Children(func() {
				for si, sq := range questions {
					stepIdx := si
					sqID := userInputQuestionID(sq, si)
					stepAnswered := draft.hasAnswer(sqID, sq.isMulti())
					isCur := si == draft.step
					trackCol := p.Border
					if !p.Dark {
						trackCol = p.BorderSubtle
					}
					if isCur {
						trackCol = p.Accent
					} else if stepAnswered {
						trackCol = p.Accent.Alpha(0.45)
					}
					seg := ui.ButtonBase(c.Key(fmt.Sprintf("step-%s-%d", cardID, si))).
						Label(fmt.Sprintf(s.tr("Question %d"), si+1)).
						Grow(1).Height(12).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if !isCur && seg.Hovered() {
						trackCol = p.Accent.Alpha(0.72)
					}
					seg.Children(func() {
						ui.Box(c).FillWidth().Height(4).Radius(2).Background(trackCol).Transition(p.Transition)
					}).OnClick(func() {
						draft.step = stepIdx
					})
				}
			})
		}

		if totalQ == 0 {
			ui.Text(c, fallbackSummary).FontSize(12.5).TextColor(p.TextMuted).Selectable()
		} else {
			qi := draft.step
			q := questions[qi]
			qid := userInputQuestionID(q, qi)
			isMulti := q.isMulti()
			ui.Column(c.Key(fmt.Sprintf("uiq-%s-%d", cardID, qi))).FillWidth().Gap(6).Children(func() {
				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					if q.Header != "" {
						ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.AccentSurface).Children(func() {
							ui.Text(c, q.Header).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
						})
					}
					if isMulti {
						ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.SurfaceHover).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, s.tr("Multi-select")).FontSize(10).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						})
					}
					ui.Text(c, q.Question).FontSize(12.5).FontWeight(560).LineHeight(1.4).TextColor(p.Text).MinWidth(0).Grow(1)
				})

				if len(q.Options) > 0 {
					ui.Column(c).FillWidth().Gap(4).Children(func() {
						for oi, opt := range q.Options {
							optLbl := opt.Label
							isSel := false
							if isMulti {
								isSel = draft.multi[qid][optLbl]
							} else {
								isSel = draft.selected[qid] == optLbl
							}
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
							btn := ui.ButtonBase(c.Key(fmt.Sprintf("opt-%s-%d-%d", cardID, qi, oi))).Label(optLbl).
								FillWidth().Padding(9, 11).Gap(9).Radius(10).AlignItems(ui.Center).Justify(ui.Start).
								Background(bg).Border(1, bd).Cursor(ui.CursorPointer).Transition(p.Transition)
							if !isSel && btn.Hovered() {
								btn.Background(p.SurfaceHover)
							}
							btn.Children(func() {
								if isMulti {
									if isSel {
										ui.Box(c).Size(15, 15).Radius(4.5).Center().Shrink(0).
											Background(p.Accent).Border(1.5, p.Accent).Children(func() {
											ui.Icon(c, kubai.Check()).FontSize(10).TextColor(p.AccentFg)
										})
									} else {
										ui.Box(c).Size(15, 15).Radius(4.5).Shrink(0).Border(1.5, p.BorderStrong)
									}
								} else if isSel {
									ui.Box(c).Size(15, 15).Radius(7.5).Center().Shrink(0).
										Background(p.Accent.Alpha(0.22)).Border(1.5, p.Accent).Children(func() {
										ui.Box(c).Size(6.5, 6.5).Radius(3.25).Background(p.Accent)
									})
								} else {
									ui.Box(c).Size(15, 15).Radius(7.5).Shrink(0).Border(1.5, p.BorderStrong)
								}
								ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
									ui.Text(c, optLbl).FontSize(12.5).FontWeight(540).LineHeight(1.35).TextColor(p.Text).MaxLines(2).Ellipsis("…")
									if opt.Description != "" {
										ui.Text(c, opt.Description).FontSize(11.5).LineHeight(1.35).TextColor(p.TextMuted).MaxLines(2).Ellipsis("…")
									}
								})
							}).OnClick(func() {
								if isMulti {
									if draft.multi[qid] == nil {
										draft.multi[qid] = make(map[string]bool, len(q.Options))
									}
									if draft.multi[qid][optLbl] {
										delete(draft.multi[qid], optLbl)
									} else {
										draft.multi[qid][optLbl] = true
									}
								} else {
									draft.selected[qid] = optLbl
									draft.custom[qid] = ""
								}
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
						field.InputPassword(c.Key(fmt.Sprintf("in-%s-%d", cardID, qi)), &val, field.InputProps{
							Placeholder: ph,
							Size:        ltheme.Small,
						}).FillWidth()
					} else {
						glassFieldInput(c.Key(fmt.Sprintf("in-%s-%d", cardID, qi)), p, &val, field.InputProps{
							Placeholder: ph,
							Size:        ltheme.Small,
						}).FillWidth()
					}
					if val != draft.custom[qid] {
						draft.custom[qid] = val
						if !isMulti && strings.TrimSpace(val) != "" {
							draft.selected[qid] = ""
						}
					}
				}
			})
		}

		// Require the active question to be answered before advancing to the next
		// question or submitting on the final question.
		canNext := !isLast && curAnswered
		canSubmit := totalQ == 0 || (curAnswered && answeredCount > 0)

		footer := ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center)
		if !isMultiQ {
			footer.Justify(ui.End)
		}
		footer.Children(func() {
			onPrev := func() {
				if draft.step > 0 {
					draft.step--
				}
			}
			onNext := func() {
				if !canNext {
					return
				}
				if draft.step < totalQ-1 {
					draft.step++
				}
			}
			onSubmit := func() {
				if !canSubmit {
					return
				}
				if onSubmitAnswers != nil {
					onSubmitAnswers(buildUserInputAnswers(questions, draft))
				}
			}

			if p.Nebula {
				nebulaSecondaryButton(c, p, cardID+"/decline", s.tr("Skip"), nil, 28, false, onDecline)
				if isMultiQ {
					ui.Spacer(c)
					if draft.step > 0 {
						nebulaSecondaryButton(c, p, cardID+"/prev", s.tr("Previous"), kubai.ChevronLeft(), 28, false, onPrev)
					}
				}
				if !isLast {
					nebulaGradientButton(c, p, cardID+"/next", s.tr("Next"), kubai.ChevronRight(), 28, !canNext, onNext)
				} else {
					nebulaGradientButton(c, p, cardID+"/submit", s.tr("Submit answer"), kubai.SendHorizontal(), 28, !canSubmit, onSubmit)
				}
			} else {
				lobeBtn(c, p, cardID+"/decline", s.tr("Skip"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.X(),
				}).OnClick(onDecline)
				if isMultiQ {
					ui.Spacer(c)
					if draft.step > 0 {
						lobeBtn(c, p, cardID+"/prev", s.tr("Previous"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.ChevronLeft(),
						}).OnClick(onPrev)
					}
				}
				if !isLast {
					lobeBtn(c, p, cardID+"/next", s.tr("Next"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.ChevronRight(),
						Disabled: !canNext,
					}).OnClick(onNext)
				} else {
					lobeBtn(c, p, cardID+"/submit", s.tr("Submit answer"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.Check(),
						Disabled: !canSubmit,
					}).OnClick(onSubmit)
				}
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
			ui.Icon(c, kubai.KeyRound()).FontSize(15).TextColor(p.Warning).Shrink(0)
			ui.Text(c, s.tr("Permission requested")).FontSize(13).FontWeight(640).TextColor(p.Text)
			ui.Spacer(c)
			if p.Nebula {
				nebulaStatusPill(c, s.tr("Waiting for review"), p.Warning)
			} else {
				display.Tag(c, s.tr("Permissions"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
				if !a.ExpiresAt.IsZero() {
					ui.Text(c, a.ExpiresAt.Local().Format("15:04:05")).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted)
				}
			}
		})

		ui.Scroll(c.Key("perm-detail-"+a.ID)).MaxHeight(100).FillWidth().Padding(8, scrollbarGutter, 8, 10).ScrollbarInsets(2, 0, 2, 0).Radius(8).
			Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
			ui.Text(c, detail).Font(p.CodeFont).FontSize(11.5).LineHeight(1.45).TextColor(p.Text).Selectable()
		})

		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			onDecline := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil)
			}
			onSession := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "acceptForSession"}, nil, nil)
			}
			onTurn := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "accept"}, nil, nil)
			}
			if p.Nebula {
				nebulaSecondaryButton(c, p, a.ID+"/accept", s.tr("Allow for turn"), kubai.Check(), 28, false, onTurn)
				nebulaSecondaryButton(c, p, a.ID+"/session", s.tr("Allow for session"), kubai.ShieldCheck(), 28, false, onSession)
				ui.Spacer(c)
				nebulaDangerButton(c, p, a.ID+"/decline", s.tr("Decline"), kubai.X(), 28, false, false, onDecline)
			} else {
				ui.Spacer(c)
				lobeBtn(c, p, a.ID+"/decline", s.tr("Decline"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.X()}).OnClick(onDecline)
				lobeBtn(c, p, a.ID+"/session", s.tr("Allow for session"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.ShieldCheck()}).OnClick(onSession)
				lobeBtn(c, p, a.ID+"/accept", s.tr("Allow for turn"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Check()}).OnClick(onTurn)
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
			ui.Icon(c, kubai.ShieldAlert()).FontSize(16).TextColor(p.Warning).Shrink(0)
			ui.Text(c, s.tr("Approval required")+" · "+methodLabel).FontSize(13.5).FontWeight(640).TextColor(p.Text)
			ui.Spacer(c)
			if !a.ExpiresAt.IsZero() {
				ui.Text(c, a.ExpiresAt.Local().Format("15:04:05")).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle)
			}
		})

		ui.Column(c).FillWidth().Padding(10, 12).Radius(9).Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
			ui.Text(c, a.Summary).Font(p.CodeFont).FontSize(12).LineHeight(1.5).TextColor(p.Text).Selectable()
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
					ui.Scroll(c.Key("proposed-diff-"+a.ID)).MaxHeight(120).FillWidth().Padding(0, 4, 0, 0).ScrollbarInsets(2, 0, 2, 0).Radius(8).
						Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
						renderSyntaxCode(c, "approval-hl-"+a.ID, entry.Text, "diff", p.CodeFont, 11.5, 1.52, true, 8, 10)
					})
					break
				}
			}
		}

		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			onDecline := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil)
			}
			onSession := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "acceptForSession"}, nil, nil)
			}
			onOnce := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "accept"}, nil, nil)
			}
			if p.Nebula {
				nebulaGradientButton(c, p, a.ID+"/accept", s.tr("Allow once"), kubai.Check(), 30, false, onOnce)
				nebulaSecondaryButton(c, p, a.ID+"/session", s.tr("Allow for session"), kubai.ShieldCheck(), 30, false, onSession)
				ui.Spacer(c)
				nebulaDangerButton(c, p, a.ID+"/decline", s.tr("Decline"), kubai.X(), 30, false, false, onDecline)
			} else {
				ui.Spacer(c)
				lobeBtn(c, p, a.ID+"/decline", s.tr("Decline"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.X()}).OnClick(onDecline)
				lobeBtn(c, p, a.ID+"/session", s.tr("Allow for session"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.ShieldCheck()}).OnClick(onSession)
				lobeBtn(c, p, a.ID+"/accept", s.tr("Allow once"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Check()}).OnClick(onOnce)
			}
		})
	})
}
