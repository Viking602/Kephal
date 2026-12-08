package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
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
func (s *desktop) planCard(p palette, t domain.Thread, v *sessionView, e domain.Entry, isRunActive bool) {
	data := v.entryDataSig(e)
	open := func() bool { return v.isExpanded("plan:" + e.ID) }
	fold := s.animatedDisclosureProgress(open, s.reduceMotion)
	ui.Dynamic(func() {
		_ = s.rxInit().language.Get()
		s.renderPlanCard(t, data.Get(), isRunActive, open, fold, func() { v.toggleExpanded("plan:" + e.ID) })
	})
}

func (s *desktop) renderPlanCard(t domain.Thread, e domain.Entry, isRunActive bool, open func() bool, fold *ui.Animated, toggle func()) {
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

	tileColor := s.palColor(func(p palette) style.Color {
		if failedCount > 0 {
			return p.Danger
		}
		if allDone {
			return p.Success
		}
		return p.Accent
	})
	card := ui.Column().Key("plan-acc-"+e.ID).
		Style(style.Width(style.Fill), style.MaxWidth(760), style.Radius(12), style.BorderWidth(1), style.Overflow(style.Clip),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.BorderColor(settingsGlassCardBorder(p)),
					style.Shadow(style.BoxShadow{Y: 2, Blur: 10, Color: settingsGlassCardShadow(p)}))
			})).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })
	card.Children(func() {
		title := s.trSig("Execution plan")
		if totalSteps == 0 && plan.Markdown != "" {
			title = s.trSig("Implementation plan")
		}
		hover := ui.NewSignal(false)
		trigger := ui.ButtonBase().Key("plan-toggle-"+e.ID).Label(title).Expanded(open).Style(
			style.Width(style.Fill), style.Height(38), style.Padding(0, 11), style.Gap(8),
			style.Align(style.Center), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
				return style.Of(p.TransitionAttr, style.Hover(style.Background(settingsGlassHoverBg(p))))
			}),
		).OnHover(hover.Set).OnClick(toggle)
		trigger.Children(func() {
			ui.Box().Style(style.Width(22), style.Height(22), style.Radius(6.5), style.Align(style.Center),
				style.Justify(style.Center), style.NoShrink(true), style.BorderWidth(1),
				style.Background(func() style.Color {
					if s.pal().Dark {
						return tileColor().Alpha(0.18)
					}
					return tileColor().Alpha(0.11)
				}),
				style.BorderColor(func() style.Color {
					if s.pal().Dark {
						return tileColor().Alpha(0.30)
					}
					return tileColor().Alpha(0.24)
				})).Children(func() {
				ui.Icon(kubai.ListChecks()).Style(style.FontSize(12.5), style.TextColor(tileColor))
			})
			ui.Text(title).Style(style.FontSize(12.5), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.NoShrink(true))
			if totalSteps > 0 {
				planProgressBadges(s.pal, "", doneCount, totalSteps, failedCount, skippedCount, allDone, s.isZH())
			} else if isLive {
				ui.Row().Style(style.Height(20), style.Padding(0, 7), style.Radius(999), style.Align(style.Center),
					style.NoShrink(true), style.Background(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.10) })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.22) }))).
					Children(func() {
						ui.Text(s.trSig("Drafting…")).Style(style.FontSize(10.5), style.FontWeight(550), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })), style.SingleLine(true))
					})
			}
			ui.Show(func() bool { return !open() && activeStep != "" }, func() {
				s.eventDividerDot()
				ui.Text(activeStep).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true),
					style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
			}, func() { ui.Spacer() })
			planExpandTogglePill(s.pal, open, fold.Get, hover.Get, s.tr)
		})
		s.animatedDisclosureBody("plan-body-"+e.ID, open, fold, func() {
			ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Margin(0, 12), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.55) })))
			ui.Column().Style(style.Width(style.Fill), style.Padding(6, 12, 10, 12), style.Gap(6)).Children(func() {
				if plan.Explanation != "" {
					ui.Text(plan.Explanation).Style(style.FontSize(12), style.LineHeight(1.48), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.Padding(2, 10)).Selectable()
				}
				if totalSteps > 0 {
					renderPlanStepRail(s.pal, "plan-step-"+e.ID, plan.Steps, s.tr)
				} else if plan.Markdown != "" {
					s.chatMarkdown(t, e.ID+"/plan-md", plan.Markdown, lmarkdown.MarkdownProps{
						Variant: lmarkdown.Chat, FontSize: 12.5, LineHeight: 1.52, Animated: isLive,
						Smoothing: lmarkdown.Balanced, Granularity: lmarkdown.ByChar,
					})
				}
			})
		})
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

func (s *desktop) centeredEventDivider(p palette, key string, content func()) ui.Element {
	return s.eventDivider(key, false, content)
}

func (s *desktop) eventDivider(key string, instant bool, content func()) ui.Element {
	return ui.Row().Key(key).Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10), style.Padding(4, 0)).Children(func() {
		ui.Box().Style(style.Grow(1), style.MinWidth(16), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
		ui.Row().Style(style.Height(26), style.Padding(0, 10), style.Gap(6), style.Radius(999), style.Align(style.Center), style.Shrink(1), style.MinWidth(0), style.Background(s.palColor(func(p palette) style.Color { return p.Surface })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Style(s.palStyle(func(p palette) style.Attr {
			if instant || s.reduceMotionIn(ui.Current()) {
				return style.Attr{}
			}
			return p.TransitionAttr
		})).Children(content)
		ui.Box().Style(style.Grow(1), style.MinWidth(16), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
	})
}

func dividerDot[P paletteValue](pal P) {
	ui.Text("·").Style(style.FontSize(11), style.TextColor(func() style.Color { return readPalette(pal).TextSubtle }),
		style.SingleLine(true), style.NoShrink(true))
}

func (s *desktop) eventDividerDot() {
	dividerDot(s.pal)
}

func (s *desktop) expandableCenteredEventDivider(p palette, v *sessionView, key string, ic *ui.SVG, icCol style.Color,
	spinIcon bool, label string, titleCol style.Color, fullText string,
) {
	s.expandableEventDivider(v, key, ic, func() style.Color { return icCol },
		spinIcon, label, func() style.Color { return titleCol }, fullText)
}

func (s *desktop) expandableEventDivider(
	v *sessionView, key string, ic *ui.SVG, icCol func() style.Color,
	spinIcon bool, label string, titleCol func() style.Color, fullText string,
) {
	preview := firstNonEmptyLine(fullText)
	open, toggle := eventDisclosure(v, key)
	prog := s.animatedDisclosureProgress(open, s.reduceMotion)
	ui.Column().Key(key + "/acc").Style(style.Width(style.Fill)).Children(func() {
		tr := ui.ButtonBase().Key(key+"/toggle").Label(label).Expanded(open).Group().
			Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10), style.Padding(4, 0),
				style.Cursor(style.CursorPointer)).OnClick(toggle)
		tr.Children(func() {
			ui.Box().Style(style.Grow(1), style.MinWidth(16), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
			ui.Row().Style(style.Height(26), style.Padding(0, 10), style.Gap(6), style.Radius(999), style.Align(style.Center),
				style.Shrink(1), style.MinWidth(0), style.MaxWidth(620), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(p.TransitionAttr, style.Background(p.Surface), style.GroupHover(style.Background(p.SurfaceHover)))
				}),
			).Children(func() {
				if spinIcon {
					paintSpinningIcon(key+"/spin", ic, 12, 12, icCol, 1100*time.Millisecond, s.reduceMotion)
				} else {
					ui.Icon(ic).Style(style.FontSize(12), style.TextColor(icCol), style.NoShrink(true))
				}
				ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(titleCol), style.SingleLine(true), style.NoShrink(true))
				s.eventDividerDot()
				ui.Text(preview).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
				s.traceFoldChevron(prog)
			})
			ui.Box().Style(style.Grow(1), style.MinWidth(16), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
		})
		s.animatedDisclosureBody(key+"/body", open, prog, func() {
			ui.Column().Style(style.Width(style.Fill), style.Align(style.Center), style.Padding(2, 16, 4, 16)).Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.MaxWidth(640), style.Padding(8, 11), style.Gap(6), style.Radius(10), style.Background(s.palColor(func(p palette) style.Color { return p.Surface })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
						ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(titleCol), style.SingleLine(true))
						ui.Spacer()
						action.CopyButton(fullText, action.CopyButtonProps{Size: ltheme.Small}).Key("copy-" + key)
					})
					ui.ScrollView().Key("body-"+key).Style(style.MaxHeight(140), style.Width(style.Fill), style.Padding(6, scrollbarGutter, 6, 9), style.Radius(7), style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.CodeBorder }))).ScrollbarInsets(style.Pad(2, 0, 2, 0)).
						Children(func() {
							ui.Text(fullText).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5), style.LineHeight(1.48), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted }))).Selectable()
						})
				})
			})
		})
	})
}

func eventDisclosure(v *sessionView, key string) (func() bool, func()) {
	if v != nil {
		return func() bool { return v.isExpanded(key) }, func() { v.toggleExpanded(key) }
	}
	open := ui.NewSignal(false)
	return open.Get, func() { open.Set(!open.Peek()) }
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
func (s *desktop) runtimeEventEntry(p palette, v *sessionView, e domain.Entry, isRunActive bool) {
	rx := s.rxInit()
	getEntry := func() domain.Entry { return e }
	if v != nil {
		getEntry = v.entryDataSig(e).Get
	}
	active := ui.NewMemo(func() bool {
		_ = rx.runsRev.Get()
		if run, found := s.run(e.RunID); found {
			switch run.State {
			case domain.Running, domain.Dispatching, domain.Cancelling, domain.NeedsReconcile:
				return true
			default:
				return false
			}
		}
		return isRunActive
	})
	retryStatus := ui.NewMemo(func() string {
		entry := getEntry()
		if !strings.EqualFold(strings.TrimSpace(entry.Title), "retry") {
			return ""
		}
		if v != nil {
			_ = v.rxInit().historyRev.Get()
		}
		return effectiveRetryStatus(s, v, entry, active.Get())
	})
	ui.Dynamic(func() {
		_ = rx.language.Get()
		s.renderRuntimeEvent(p, v, getEntry(), active.Get(), retryStatus.Get())
	})
}

func (s *desktop) renderRuntimeEvent(p palette, v *sessionView, e domain.Entry, isRunActive bool, retryStatus string) {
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
		s.centeredEventDivider(p, "ev-div-"+e.ID, func() {
			ui.Icon(ic).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
			ui.Text(text).Style(style.FontSize(11.5), style.FontWeight(500), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
		})
		return

	case "reroute":
		fromM := jsonStringField(obj, "fromModel")
		toM := jsonStringField(obj, "toModel")
		reason := s.humanizeEventReason(jsonStringField(obj, "reason"))
		s.centeredEventDivider(p, "ev-reroute-"+e.ID, func() {
			if fromM != "" {
				if prov := inferModelProvider(fromM, ""); prov != "" {
					runtimeLogo(prov, 12)
				}
				ui.Text(shortModelDisplay(fromM)).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
				if toM != "" {
					ui.Icon(kubai.ArrowRight()).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
				}
			}
			if toM != "" {
				if prov := inferModelProvider(toM, ""); prov != "" {
					runtimeLogo(prov, 12)
				}
				ui.Text(shortModelDisplay(toM)).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.NoShrink(true))
			}
			if fromM != "" || toM != "" {
				s.eventDividerDot()
			} else {
				ui.Icon(kubai.Shuffle()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.Info })), style.NoShrink(true))
			}
			ui.Text(s.tr("Model rerouted")).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
			if reason != "" {
				s.eventDividerDot()
				ui.Text(reason).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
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
		s.centeredEventDivider(p, "ev-async-ask-"+e.ID, func() {
			ui.Icon(kubai.CircleHelp()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })), style.NoShrink(true))
			ui.Text(s.tr("Async question")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.NoShrink(true))
			if len(qs) > 1 {
				s.eventDividerDot()
				ui.Textf("%d", len(qs)).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
			}
			if preview != "" {
				s.eventDividerDot()
				ui.Text(preview).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
			}
		})
		return

	case "ratelimit":
		used := jsonInt64Field(obj, "usedPercent")
		resetsAt := jsonInt64Field(obj, "resetsAt")
		limitName := s.humanizeEventReason(jsonStringField(obj, "limitName"))
		depleted := jsonBoolField(obj, "depleted")
		isHard := e.Status == "failed" || used >= 100 || depleted

		toneCol := s.palColor(func(p palette) style.Color {
			if isHard {
				return p.Danger
			}
			return p.Warning
		})
		titleCol := s.palColor(func(p palette) style.Color {
			if isHard {
				return p.Danger
			}
			return p.Text
		})
		label := s.tr("Quota warning")
		if isHard {
			label = s.tr("Rate limit reached")
		}
		divider := s.eventDivider("ev-rl-"+e.ID, true, func() {
			ui.Icon(kubai.Gauge()).Style(style.FontSize(12), style.TextColor(toneCol), style.NoShrink(true))
			ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(titleCol), style.SingleLine(true), style.NoShrink(true))
			if limitName != "" {
				s.eventDividerDot()
				ui.Text(limitName).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
			}
			if depleted {
				s.eventDividerDot()
				ui.Text(s.tr("Credits depleted")).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(toneCol), style.SingleLine(true), style.NoShrink(true))
			} else if used > 0 {
				clamped := min(int64(100), max(int64(0), used))
				s.eventDividerDot()
				ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Box().Style(style.Width(36), style.Height(4), style.Radius(999), style.Background(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.25) })), style.Overflow(style.Clip)).Children(func() {
						w := float32(clamped) / 100.0 * 36.0
						if w > 0.5 {
							ui.Box().Style(style.Width(w), style.Height(4), style.Radius(999), style.Background(toneCol))
						}
					})
					ui.Textf("%d%%", clamped).Style(style.FontSize(11.5), style.FontWeight(600), style.FontFeatures("tnum"), style.TextColor(toneCol), style.SingleLine(true))
				})
			} else if msgText != "" {
				s.eventDividerDot()
				ui.Text(truncateInline(msgText, 48)).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
			}
			if clk := formatResetClock(resetsAt); clk != "" {
				resetText := "resets " + clk
				if zh {
					resetText = clk + " 重置"
				}
				s.eventDividerDot()
				ui.Text(resetText).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
			}
		})
		if v != nil && v.liveArrived[e.ID] {
			delete(v.liveArrived, e.ID)
			c := ui.Current()
			if !p.InstantTransition && !ui.Untrack(func() bool { return s.reduceMotionIn(c) }) && !s.themeWaveActivePeek() && !s.snapTimelineStream(v, c.Now()) {
				divider.Style(style.Enter(style.Opacity(0), style.Y(6)),
					ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 220 * time.Millisecond, Ease: motion.SoftEase}, Opacity: true, Pose: true}))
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
				s.centeredEventDivider(p, "ev-hook-err-"+e.ID, func() {
					ui.Icon(kubai.Zap()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })), style.NoShrink(true))
					ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })), style.SingleLine(true), style.NoShrink(true))
					s.eventDividerDot()
					ui.Text(detail).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
				})
			} else {
				danger := s.palColor(func(p palette) style.Color { return p.Danger })
				s.expandableEventDivider(v, "ev-hook-err:"+e.ID, kubai.Zap(), danger, false, label, danger, detail)
			}
			return
		}
		s.hookGroupDivider(v, timelineRow{key: "ev-" + e.ID, hooks: []domain.Entry{e}, isLive: isRunActive})
		return

	case "guardian":
		running := isRunActive && (strings.EqualFold(e.Status, "inProgress") || strings.EqualFold(e.Status, "running"))
		failed := strings.EqualFold(e.Status, "failed")
		ic := kubai.ShieldCheck()
		icCol := s.palColor(func(p palette) style.Color { return p.Success })
		risk := jsonStringField(obj, "riskLevel")
		label := s.tr("Auto safety review")
		if running {
			label += " · " + s.tr("Reviewing…")
			icCol = s.palColor(func(p palette) style.Color { return p.Accent })
		} else if failed {
			ic = kubai.ShieldAlert()
			icCol = s.palColor(func(p palette) style.Color { return p.Danger })
			label += " · " + s.tr("Blocked")
		} else {
			label += " · " + s.tr("Approved")
		}
		if risk != "" {
			label += " (" + risk + ")"
		}
		s.expandableQuietEventRow(v, "ev-"+e.ID, ic, icCol, label, msgText, running)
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
		stAnim, stSettle := s.stepSettleState(v, "ev-st/"+e.ID, running, func() liveStepSnapshot {
			return liveStepSnapshot{icon: kubai.LoaderCircle(), verb: label, hadShimmer: true}
		})
		s.centeredEventDivider(p, "ev-st-"+e.ID, func() {
			if running {
				paintSpinningIcon("st-spin-"+e.ID, kubai.LoaderCircle(), 12, 12, s.palColor(func(p palette) style.Color { return p.TextMuted }), 1100*time.Millisecond, s.reduceMotion)
				liveText("ev-st-lbl-"+e.ID, label, true, s.reduceMotion).
					Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
			} else if stSettle != nil && stAnim != nil {
				v1SettlingIconSlot(s.pal, "st-ic-"+e.ID, stAnim.snap.icon, kubai.Sparkles(), 12, 12,
					func(p palette) style.Color { return p.TextMuted },
					func(p palette) style.Color { return p.IconMuted },
					stAnim.startedAt, stSettle)
				lblEl := ui.Text(label).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
				applySettlingShimmerMask(lblEl, stSettle)
			} else {
				ui.Icon(kubai.Sparkles()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
				ui.Text(label).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
			}
		})
		return
	}

	// Diagnostics: retry, warning, auth, error, interrupt — centered backdrop pill matching handoff dividers
	ic := kubai.TriangleAlert()
	toneCol := s.palColor(func(p palette) style.Color { return p.Warning })
	label := s.tr("Warning")
	spinIcon := false
	isErrTone := false
	switch titleKey {
	case "retry":
		switch retryStatus {
		case "completed":
			ic = kubai.Check()
			toneCol = s.palColor(func(p palette) style.Color { return p.Success })
			label = s.tr("Recovered on retry")
		case "failed":
			ic = kubai.CircleAlert()
			isErrTone = true
			label = s.tr("Auto-retry failed")
		case "cancelled", "interrupted":
			ic = kubai.CirclePause()
			toneCol = s.palColor(func(p palette) style.Color { return p.TextMuted })
			label = s.tr("Auto-retry stopped")
		default:
			ic = kubai.RefreshCw()
			label = s.tr("Retrying request")
			spinIcon = isRunActive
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
	titleCol := s.palColor(func(p palette) style.Color { return p.Text })
	if isErrTone {
		toneCol = s.palColor(func(p palette) style.Color { return p.Danger })
		titleCol = toneCol
	}
	if msgText == "" {
		return
	}

	isMultiLine := strings.Contains(msgText, "\n") || resultDisplayWidth(msgText) > 76
	if !isMultiLine {
		s.centeredEventDivider(p, "diag-"+e.ID, func() {
			if spinIcon {
				paintSpinningIcon("diag-spin-"+e.ID, ic, 12, 12, toneCol, 1100*time.Millisecond, s.reduceMotion)
			} else {
				ui.Icon(ic).Style(style.FontSize(12), style.TextColor(toneCol), style.NoShrink(true))
			}
			ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(titleCol), style.SingleLine(true), style.NoShrink(true))
			s.eventDividerDot()
			ui.Text(msgText).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
		})
		return
	}

	s.expandableEventDivider(v, "diag:"+e.ID, ic, toneCol, spinIcon, label, titleCol, msgText)
}

// effectiveRetryStatus resolves the display status of a "retry" timeline entry.
// When the recorded status is still pending ("inProgress", "warning", or ""),
// it inspects subsequent entries in the same run (and the run's terminal state
// once settled) so recovered or historical retries never remain stuck showing
// "Retrying request".
func effectiveRetryStatus(s *desktop, v *sessionView, e domain.Entry, isRunActive bool) string {
	raw := strings.ToLower(strings.TrimSpace(e.Status))
	switch raw {
	case "completed", "failed", "cancelled", "interrupted":
		return raw
	}
	if v != nil && e.RunID != "" {
		hasProgress := false
		supersededBeforeProgress := false
		resultStatus := ""
		for i := len(v.history) - 1; i >= 0; i-- {
			next := v.history[i]
			if next.Seq <= e.Seq {
				break
			}
			if next.RunID != e.RunID {
				continue
			}
			switch next.Kind {
			case "tool", "reasoning", "assistant", "plan", "subagent":
				hasProgress = true
				supersededBeforeProgress = false
			case "result":
				if resultStatus == "" {
					switch domain.State(strings.TrimSpace(next.Status)) {
					case domain.Failed:
						resultStatus = "failed"
					case domain.Interrupted:
						resultStatus = "cancelled"
					default:
						resultStatus = "completed"
					}
				}
			case "event", "diagnostic":
				if strings.EqualFold(strings.TrimSpace(next.Title), "retry") {
					supersededBeforeProgress = true
				}
			}
		}
		if supersededBeforeProgress {
			return "failed"
		}
		if hasProgress {
			return "completed"
		}
		if resultStatus != "" {
			return resultStatus
		}
	}
	if !isRunActive {
		if s != nil && e.RunID != "" {
			for i := len(s.snapshot.Runs) - 1; i >= 0; i-- {
				r := s.snapshot.Runs[i]
				if r.ID != e.RunID {
					continue
				}
				switch r.State {
				case domain.Failed:
					return "failed"
				case domain.Interrupted:
					return "cancelled"
				default:
					return "completed"
				}
			}
		}
		return "completed"
	}
	return raw
}

func (s *desktop) expandableQuietEventRow(v *sessionView, key string, ic *ui.SVG, icCol func() style.Color, label, detail string, running bool) {
	hasDetail := strings.TrimSpace(detail) != ""
	open, toggle := eventDisclosure(v, key)
	qAnim, qSettle := s.stepSettleState(v, "qev/"+key, running, func() liveStepSnapshot {
		return liveStepSnapshot{icon: kubai.LoaderCircle(), verb: label, hadShimmer: true}
	})
	ui.Column().Key(key + "/acc").Style(style.Width(style.Fill)).Children(func() {
		var prog *ui.Animated
		btn := ui.ButtonBase().Key(key+"/toggle").Label(label).Disabled(!hasDetail).
			Style(style.AlignSelf(style.Start), style.MaxWidth(720), style.Height(25), style.Padding(0, 6, 0, 2),
				style.Gap(6), style.Radius(6), style.Align(style.Center))
		if hasDetail {
			prog = s.animatedDisclosureProgress(open, s.reduceMotion)
			btn.Expanded(open).Style(style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
				return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.60))))
			})).OnClick(toggle)
		}
		btn.Children(func() {
			if running {
				paintSpinningIcon(key+"/qev-spin", kubai.LoaderCircle(), 13, 12.5, icCol, 1100*time.Millisecond, s.reduceMotion)
				liveText(key+"/live-lbl", label, true, s.reduceMotion).
					Style(style.FontSize(12), style.FontWeight(480), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
			} else if qSettle != nil && qAnim != nil {
				v1SettlingIconSlot(s.pal, key+"/qev-ic", qAnim.snap.icon, ic, 13, 12.5,
					func(palette) style.Color { return icCol() },
					func(palette) style.Color { return icCol() },
					qAnim.startedAt, qSettle)
				lblEl := ui.Text(label).Style(style.FontSize(12), style.FontWeight(480), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
				applySettlingShimmerMask(lblEl, qSettle)
			} else {
				ui.Icon(ic).Style(style.FontSize(12.5), style.TextColor(icCol), style.NoShrink(true))
				ui.Text(label).Style(style.FontSize(12), style.FontWeight(480), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
			}
			if prog != nil {
				s.traceFoldChevron(prog)
			}
		})
		if prog != nil {
			s.animatedDisclosureBody(key+"/body", open, prog, func() {
				ui.Box().Style(style.Width(style.Fill), style.MaxWidth(680), style.Margin(3, 0, 4, 18), style.Padding(7, 10),
					style.Radius(8), style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.CodeBorder }))).Children(func() {
					ui.Text(detail).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5), style.LineHeight(1.46), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted }))).Selectable()
				})
			})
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

type turnHookInspector struct {
	key  string
	open *ui.Signal[bool]
}

// Keep the open inspector with the session so new hook events can replace
// the badge and its contents without dismissing the inspector.
func (v *sessionView) hookInspectorTrigger(key string) (*ui.Signal[bool], func()) {
	if v == nil {
		open := ui.NewSignal(false)
		return open, func() { open.Set(!open.Peek()) }
	}
	inspector := &v.timelineCache.hookInspector
	open := inspector.open
	if inspector.key != key || open == nil {
		open = ui.NewSignal(false)
	}
	return open, func() {
		if inspector.open != nil && inspector.open != open {
			inspector.open.Set(false)
		}
		inspector.key, inspector.open = key, open
		open.Set(!open.Peek())
	}
}

// turnHooks renders the turn-level badge and its grouped hook inspector.
func (s *desktop) turnHooks(v *sessionView, key string, entries []domain.Entry, isLive bool) {
	if len(entries) == 0 {
		return
	}
	_, total, failed, running, totalMs := summarizeHookStages(entries, false)
	active := isLive && running > 0
	open, toggle := v.hookInspectorTrigger(key)
	label := s.trPairSig(fmt.Sprintf("Hooks (%d)", total), fmt.Sprintf("钩子 (%d)", total))
	btn := ui.ButtonBase().Key(key+"/hooks").Label(label).Expanded(open.Get).Group().
		Style(style.Height(20), style.Padding(0, 5), style.Gap(3.5), style.Radius(6), style.Align(style.Center),
			style.NoShrink(true), style.Cursor(style.CursorPointer), s.hooksTriggerStyle(open.Get, failed > 0)).
		OnClick(toggle)
	fg := s.palColor(func(p palette) style.Color {
		switch {
		case failed > 0:
			return p.FailAccent
		case active:
			return p.RunAccent
		case open.Get():
			return p.TextMuted
		default:
			return p.TextSubtle.Alpha(0.78)
		}
	})
	btn.Children(func() {
		if active {
			ui.Show(func() bool { return !s.reduceMotion() }, func() {
				paintSpinningIcon(key+"/hk-spin", kubai.LoaderCircle(), 11, 11, fg, 1100*time.Millisecond, s.reduceMotion)
			}, func() {
				ui.Icon(kubai.Zap()).Style(style.FontSize(11), style.TextColor(fg), style.NoShrink(true))
			})
		} else {
			ui.Icon(kubai.Zap()).Style(style.FontSize(11), style.TextColor(fg), style.NoShrink(true))
		}
		en, zh := fmt.Sprint(total), fmt.Sprint(total)
		if failed > 0 {
			en, zh = fmt.Sprintf("%d failed", failed), fmt.Sprintf("%d 失败", failed)
		}
		ui.Text(s.trPairSig(en, zh)).Style(style.FontSize(10.5), style.FontWeight(560),
			style.FontFeatures("tnum"), style.TextColor(fg), style.SingleLine(true))
	})
	ui.Show(func() bool { return !open.Get() }, func() {
		tip := s.trPairSig(fmt.Sprintf("%d hooks", total), fmt.Sprintf("已执行 %d 个钩子", total))
		overlay.Tooltip(btn, func() string {
			if dur := formatHookDuration(totalMs); dur != "" {
				return tip() + " · " + dur
			}
			return tip()
		}, overlay.TooltipProps{})
	})
	s.renderHookInspectorPopover(key+"/hooks-pop", btn, open, entries, isLive)
}

func (s *desktop) hooksTriggerStyle(open func() bool, failed bool) style.Attr {
	return s.palStyle(func(p palette) style.Attr {
		base, hover := style.Transparent, p.SurfaceHover.Alpha(0.75)
		if failed {
			base, hover = p.Danger.Alpha(0.11), p.Danger.Alpha(0.18)
		}
		if open() {
			base = hover
		}
		return style.Of(p.TransitionAttr, style.Background(base),
			style.Hover(style.Background(hover)), style.FocusVisible(style.Background(hover)))
	})
}

// hookGroupDivider groups hooks that ran outside a turn into one disclosure.
func (s *desktop) hookGroupDivider(v *sessionView, row timelineRow) {
	if len(row.hooks) == 0 {
		return
	}
	_, _, failed, _, _ := summarizeHookStages(row.hooks, false)
	label := ui.NewMemo(func() string {
		_ = s.rxInit().language.Get()
		zh := s.isZH()
		stages, total, _, _, totalMs := summarizeHookStages(row.hooks, zh)
		summary := fmt.Sprintf("%d hooks ran", total)
		if zh {
			summary = fmt.Sprintf("已执行 %d 个钩子", total)
		} else if total == 1 {
			summary = "1 hook ran"
		}
		if len(stages) == 1 && stages[0].label != "" {
			summary = fmt.Sprintf("%s · %d", stages[0].label, total)
			if zh {
				summary += " 个钩子"
			}
		}
		if dur := formatHookDuration(totalMs); dur != "" {
			summary += " · " + dur
		}
		return summary
	})
	ui.Row().Key("hk-div-"+row.key).Style(style.Width(style.Fill), style.Padding(4, 0), style.Gap(10), style.Align(style.Center)).Children(func() {
		ui.Box().Style(style.Grow(1), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
		open, toggle := v.hookInspectorTrigger(row.key)
		trigger := ui.ButtonBase().Key("hk-div-btn-"+row.key).Label(label.Get).Expanded(open.Get).
			Style(style.Height(22), style.Padding(0, 8), style.Gap(5), style.Radius(999), style.Align(style.Center),
				style.NoShrink(true), style.Cursor(style.CursorPointer), s.hooksTriggerStyle(open.Get, failed > 0)).
			OnClick(toggle)
		trigger.Children(func() {
			ui.Icon(kubai.Zap()).Style(style.FontSize(11.5), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
				if failed > 0 {
					return p.FailAccent
				}
				return p.IconMuted
			})))
			ui.Text(label.Get).Style(style.FontSize(11.5), style.FontWeight(500), style.FontFeatures("tnum"),
				style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color {
					if failed > 0 {
						return p.FailAccent
					}
					return p.TextMuted
				})))
			ui.Icon(kubai.ChevronDown()).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
		})
		s.renderHookInspectorPopover(row.key+"/div-hooks-pop", trigger, open, row.hooks, row.isLive)
		ui.Box().Style(style.Grow(1), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
	})
}

func (s *desktop) renderHookInspectorPopover(key string, anchor ui.Element, open *ui.Signal[bool], entries []domain.Entry, isLive bool) {
	c := ui.Current()
	ui.PopoverBase(anchor, open, func(panel ui.Element) {
		panel.Key(key).Style(
			style.Width(func() float32 { return min(372, max(240, c.Size().Get().Width-24)) }),
			style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.BorderColor(liquidGlassBorder(p)),
					style.Shadow(style.BoxShadow{Y: 14, Blur: 34, Color: liquidGlassShadow(p)}), s.upwardPopupTransition())
			}),
		).MaterialFunc(func() ui.Material { return liquidPopoverMaterial(s.pal(), s.stageAnimActive()) })
		panel.Children(func() {
			ui.DynamicOn(func() bool {
				_ = s.rxInit().language.Get()
				return s.isZH()
			}, func(zh bool) {
				stages, total, failed, running, totalMs := summarizeHookStages(entries, zh)
				unfinishedLabel := s.trPair("Incomplete", "未完成")
				if isLive {
					unfinishedLabel = s.trPair("Running", "运行中")
				}
				unfinishedColor := s.palColor(func(p palette) style.Color {
					if isLive {
						return p.RunAccent
					}
					return p.TextSubtle
				})
				ui.Column().Style(style.Width(style.Fill)).Children(func() {
					// Popover header: summary count, aggregate duration, and status pill
					ui.Row().Style(style.Width(style.Fill), style.Padding(10, 12), style.Gap(7), style.Align(style.Center), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })), style.BorderWidth(0, 0, 1, 0)).Children(func() {
						headerIcCol := s.palColor(func(p palette) style.Color {
							if failed > 0 {
								return p.FailAccent
							}
							return p.Accent
						})
						ui.Icon(kubai.Zap()).Style(style.Width(13), style.Height(13)).Style(style.FontSize(13), style.TextColor(headerIcCol), style.NoShrink(true))
						hdrTitle := "Hooks"
						if zh {
							hdrTitle = "钩子执行记录"
						}
						ui.Text(hdrTitle).Style(style.FontSize(12.5), style.FontWeight(620), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
						meta := fmt.Sprintf("%d", total)
						if zh {
							meta = fmt.Sprintf("%d 次", total)
						}
						if dur := formatHookDuration(totalMs); dur != "" {
							meta += " · " + dur
						}
						ui.Text(meta).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
						ui.Spacer()
						switch {
						case failed > 0:
							pillTxt := fmt.Sprintf("%d failed", failed)
							if zh {
								pillTxt = fmt.Sprintf("%d 失败", failed)
							}
							ui.Dynamic(func() { nebulaStatusPill(pillTxt, s.pal().FailAccent) })
						case running > 0:
							ui.Dynamic(func() { nebulaStatusPill(unfinishedLabel, unfinishedColor()) })
						default:
							pillTxt := "Passed"
							if zh {
								pillTxt = "全部通过"
							}
							ui.Dynamic(func() { nebulaStatusPill(pillTxt, s.pal().OkText) })
						}
					})

					// Grouped lifecycle stage list (4 concise stage rows instead of 16 raw spam rows)
					ui.ScrollView().Key(key+"/list").Style(style.MaxHeight(func() float32 { return min(300, max(120, c.Size().Get().Height-100)) }), style.Width(style.Fill)).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
						ui.Column().Style(style.Width(style.Fill), style.Padding(6, scrollbarGutter, 8, 8), style.Gap(4)).Children(func() {
							for _, st := range stages {
								dotCol := s.palColor(func(p palette) style.Color {
									if st.failed > 0 {
										return p.FailAccent
									}
									if st.running > 0 {
										return unfinishedColor()
									}
									return p.OkText
								})
								rowBg := s.palColor(func(p palette) style.Color {
									if st.failed > 0 {
										return p.Danger.Alpha(0.08)
									}
									return p.Surface
								})
								ui.Column().Style(style.Width(style.Fill), style.Padding(7, 10), style.Gap(5), style.Radius(8), style.Background(rowBg), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center)).Children(func() {
										ui.Box().Style(style.Width(6), style.Height(6)).Style(style.Radius(3), style.Background(dotCol), style.NoShrink(true))
										ui.Text(st.label).Style(style.FontSize(12), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
										if st.rawName != "" && !strings.EqualFold(st.rawName, st.label) {
											ui.Text(st.rawName).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
										}
										ui.Spacer()
										if st.count > 1 {
											ui.Row().Style(style.Height(17), style.Padding(0, 5), style.Radius(5), style.Align(style.Center), style.NoShrink(true), style.Background(s.palColor(func(p palette) style.Color { return p.SurfaceHover }))).Children(func() {
												ui.Textf("×%d", st.count).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(10.5), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
											})
										}
										if dur := formatHookDuration(st.totalMs); dur != "" {
											ui.Text(dur).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true))
										}
									})
									for _, note := range st.notes {
										txtCol := s.palColor(func(p palette) style.Color {
											if note.failed {
												return p.FailAccent
											}
											return p.TextMuted
										})
										colors := s.palStyle(func(p palette) style.Attr {
											if note.failed {
												return style.Of(style.Background(p.Danger.Alpha(0.08)), style.BorderColor(p.Danger.Alpha(0.24)))
											}
											return style.Of(style.Background(p.CodeBg), style.BorderColor(p.CodeBorder))
										})
										ui.Box().Style(style.Width(style.Fill), style.Padding(5, 8), style.Radius(6), style.BorderWidth(1), colors).Children(func() {
											ui.Text(note.text).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.LineHeight(1.4), style.TextColor(txtCol)).Selectable()
										})
									}
								})
							}
						})
					})
				})
			})
		})
	}, ui.Placement{Side: ui.SideTop, Align: style.End, Offset: 6})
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
	if v == nil {
		return nil
	}
	if v.asyncAsksRevision == 0 || v.asyncAsksHistoryLen != len(v.history) ||
		(v.asyncAsksRevision != v.historyRevision && !v.onlyStreamContentChangedSince(v.asyncAsksRevision)) {
		v.asyncAsks = nil
		for i := len(v.history) - 1; i >= 0; i-- {
			e := &v.history[i]
			if e.Kind == "input" || e.Kind == "user" || e.Kind == "steer" {
				break
			}
			if e.Kind == "event" {
				if _, ok := parseAsyncUserInputEvent(*e); ok {
					v.asyncAsks = append(v.asyncAsks, *e)
				}
			}
		}
		slices.Reverse(v.asyncAsks)
	}
	v.asyncAsksRevision = v.historyRevision
	v.asyncAsksHistoryLen = len(v.history)
	if len(v.dismissedAsyncAsks) > 0 {
		v.asyncAsks = slices.DeleteFunc(v.asyncAsks, func(e domain.Entry) bool { return v.dismissedAsyncAsks[e.ID] })
	}
	return v.asyncAsks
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
func (s *desktop) userInputApprovalCard(p palette, a domain.Approval) {
	var body userInputSummaryBody
	_ = json.Unmarshal([]byte(a.Summary), &body)
	nonBlocking := body.IsBlocking != nil && !*body.IsBlocking
	s.renderUserInputCard(p, a.ID, body.Questions, a.Summary, a.ExpiresAt, nonBlocking,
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
func (s *desktop) asyncUserInputCard(p palette, t domain.Thread, v *sessionView, activeRun domain.Run, hasActive bool, e domain.Entry) {
	qs, ok := parseAsyncUserInputEvent(e)
	if !ok {
		return
	}
	dismiss := func() {
		if v.dismissedAsyncAsks == nil {
			v.dismissedAsyncAsks = make(map[string]bool)
		}
		v.dismissedAsyncAsks[e.ID] = true
		bumpU64(v.rxInit().asyncAsksRev)
	}
	s.renderUserInputCard(p, "async-"+e.ID, qs, "", time.Time{}, true, dismiss, func(ans map[string][]string) {
		reply := formatUserInputAnswersText(qs, ans)
		dismiss()
		if reply != "" {
			s.sendAsyncAskAnswer(t.ID, activeRun.ID, hasActive, reply)
		}
	})
}

// permissionsApprovalCard renders Codex's `item/permissions/requestApproval` card
// allowing the user to decline, grant for this turn, or grant for the session.
func (s *desktop) permissionsApprovalCard(p palette, a domain.Approval) {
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

	nebula := func() bool { return s.pal().Nebula }
	ui.Column().Key("perm-"+a.ID).Style(style.Width(style.Fill), style.Padding(13, 15), style.Gap(10), style.Overflow(style.Clip), style.BorderWidth(1), s.approvalCardStyle(0.42)).MaterialFunc(func() ui.Material { return floatingApprovalGlassMaterial(s.pal()) }).
		Children(func() {
			ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.KeyRound()).Style(style.FontSize(15), style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })), style.NoShrink(true))
				ui.Text(s.trSig("Permission requested")).Style(style.FontSize(13), style.FontWeight(640), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
				ui.Spacer()
				ui.Show(nebula, func() {
					ui.Dynamic(func() { nebulaStatusPill(s.trSig("Waiting for review"), s.pal().Warning) })
				}, func() {
					display.Tag(s.tr("Permissions"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
					if !a.ExpiresAt.IsZero() {
						ui.Text(a.ExpiresAt.Local().Format("15:04:05")).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
					}
				})
			})

			ui.ScrollView().Key("perm-detail-"+a.ID).Style(style.MaxHeight(100), style.Width(style.Fill), style.Padding(8, scrollbarGutter, 8, 10), style.Radius(8), style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.CodeBorder }))).ScrollbarInsets(style.Pad(2, 0, 2, 0)).
				Children(func() {
					ui.Text(detail).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5), style.LineHeight(1.45), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text }))).Selectable()
				})

			ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				onDecline := func() {
					s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil)
				}
				onSession := func() {
					s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "acceptForSession"}, nil, nil)
				}
				onTurn := func() {
					s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "accept"}, nil, nil)
				}
				ui.Show(nebula, func() {
					nebulaSecondaryButton(s.pal, a.ID+"/accept", s.trSig("Allow for turn"), kubai.Check(), 28, false, onTurn)
					nebulaSecondaryButton(s.pal, a.ID+"/session", s.trSig("Allow for session"), kubai.ShieldCheck(), 28, false, onSession)
					ui.Spacer()
					nebulaDangerButton(s.pal, a.ID+"/decline", s.trSig("Decline"), kubai.X(), 28, false, false, onDecline)
				}, func() {
					ui.Spacer()
					lobeBtn(s.pal, a.ID+"/decline", s.trSig("Decline"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.X()}).OnClick(onDecline)
					lobeBtn(s.pal, a.ID+"/session", s.trSig("Allow for session"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.ShieldCheck()}).OnClick(onSession)
					lobeBtn(s.pal, a.ID+"/accept", s.trSig("Allow for turn"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Check()}).OnClick(onTurn)
				})
			})
		})
}

func (s *desktop) approvalCard(p palette, a domain.Approval) {
	switch a.Method {
	case "item/tool/requestUserInput":
		s.userInputApprovalCard(p, a)
		return
	case "item/permissions/requestApproval":
		s.permissionsApprovalCard(p, a)
		return
	}

	methodLabel := s.trSig("Shell")
	if a.Method == "item/fileChange/requestApproval" {
		methodLabel = s.trSig("File changes")
	}
	nebula := func() bool { return s.pal().Nebula }
	card := ui.Column().Key(a.ID).Style(style.Width(style.Fill), style.Padding(13, 15), style.Gap(10), style.Overflow(style.Clip), style.BorderWidth(1), s.approvalCardStyle(0.45)).MaterialFunc(func() ui.Material { return floatingApprovalGlassMaterial(s.pal()) })

	card.Children(func() {
		ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Icon(kubai.ShieldAlert()).Style(style.FontSize(16), style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })), style.NoShrink(true))
			approvalRequired := s.trSig("Approval required")
			ui.Text(func() string { return approvalRequired() + " · " + methodLabel() }).Style(style.FontSize(13.5), style.FontWeight(640), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
			ui.Spacer()
			if !a.ExpiresAt.IsZero() {
				ui.Text(a.ExpiresAt.Local().Format("15:04:05")).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
			}
		})

		ui.Column().Style(style.Width(style.Fill), style.Padding(10, 12), style.Radius(9), style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.CodeBorder }))).Children(func() {
			ui.Text(a.Summary).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(12), style.LineHeight(1.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text }))).Selectable()
		})

		if a.Method == "item/fileChange/requestApproval" {
			for _, entry := range s.session(a.ThreadID).history {
				if entry.ID == a.RunID+"/"+a.ItemID && entry.Text != "" {
					_, add, del := parseUnifiedDiffEditStats(entry.Text)
					if add > 0 || del > 0 {
						ui.Row().Style(style.Align(style.Center), style.Gap(6)).Children(func() {
							ui.Text(s.tr("Proposed diff")).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
							animatedDiffStats(s.pal, "appr-diff-"+a.ID, add, del, false)
						})
					}
					ui.ScrollView().Key("proposed-diff-"+a.ID).Style(style.MaxHeight(120), style.Width(style.Fill), style.Padding(0, 4, 0, 0), style.Radius(8), style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.CodeBorder }))).ScrollbarInsets(style.Pad(2, 0, 2, 0)).
						Children(func() {
							renderSyntaxCodeReactive("approval-hl-"+a.ID, func() string { return entry.Text }, "diff", func() string { return s.pal().CodeFont }, 11.5, 1.52, true, 8, 10)
						})
					break
				}
			}
		}

		ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
			onDecline := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil)
			}
			onSession := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "acceptForSession"}, nil, nil)
			}
			onOnce := func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "accept"}, nil, nil)
			}
			ui.Show(nebula, func() {
				nebulaGradientButton(s.pal, a.ID+"/accept", s.trSig("Allow once"), kubai.Check(), 30, false, onOnce)
				nebulaSecondaryButton(s.pal, a.ID+"/session", s.trSig("Allow for session"), kubai.ShieldCheck(), 30, false, onSession)
				ui.Spacer()
				nebulaDangerButton(s.pal, a.ID+"/decline", s.trSig("Decline"), kubai.X(), 30, false, false, onDecline)
			}, func() {
				ui.Spacer()
				lobeBtn(s.pal, a.ID+"/decline", s.trSig("Decline"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.X()}).OnClick(onDecline)
				lobeBtn(s.pal, a.ID+"/session", s.trSig("Allow for session"), btnOpts{Variant: action.Default, Size: ltheme.Small, Icon: kubai.ShieldCheck()}).OnClick(onSession)
				lobeBtn(s.pal, a.ID+"/accept", s.trSig("Allow once"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Check()}).OnClick(onOnce)
			})
		})
	})
}

func (s *desktop) approvalCardStyle(nebulaAlpha float32) style.Attr {
	return s.palStyle(func(p palette) style.Attr {
		alpha, radius := float32(0.35), float32(12)
		if p.Nebula {
			alpha, radius = nebulaAlpha, 14
		}
		return style.Of(style.Radius(radius), style.BorderColor(p.Warning.Alpha(alpha)),
			style.Shadow(style.BoxShadow{Y: 8, Blur: 28, Color: floatingDockGlassShadow(p)}))
	})
}
