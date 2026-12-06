package ui

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"kephal/internal/ui/kubai"
)

func (s *desktop) renderUserInputCard(c *ui.Context, p palette, cardID string, questions []userInputQuestion,
	fallbackSummary string, expiresAt time.Time, nonBlocking bool, onDecline func(), onSubmitAnswers func(map[string][]string),
) {
	title := s.tr("Input requested")
	if nonBlocking {
		title = s.tr("Async question")
	}
	card := ui.Column(c.Key("user-input-"+cardID)).Role(ui.RoleGroup).Label(title).FillWidth().MinWidth(0).Padding(12, 14).Gap(9).
		Radius(radiusCard).Clip().
		Material(floatingApprovalGlassMaterial(p)).Border(1, floatingDockGlassBorder(p)).
		Shadow(0, 8, 28, 0, floatingDockGlassShadow(p))
	draft := ui.Local(card, "draft", func() userInputDraftState {
		return userInputDraftState{
			selected: make(map[string]string), multi: make(map[string]map[string]bool), custom: make(map[string]string),
		}
	})
	total := len(questions)
	draft.step = max(0, min(draft.step, total-1))
	answered := 0
	for i, q := range questions {
		if draft.hasAnswer(userInputQuestionID(q, i), q.isMulti()) {
			answered++
		}
	}

	card.Children(func() {
		ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
			ui.Box(c).Size(24, 24).Radius(radiusBadge).Center().Shrink(0).Background(p.AccentSurface).Children(func() {
				ui.Icon(c, kubai.CircleHelp()).FontSize(14).TextColor(p.Accent)
			})
			ui.Text(c, title).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine()
			if nonBlocking {
				s.mpQuietBadge(c, p, s.tr("Non-blocking"), false, false)
			}
			ui.Spacer(c)
			if total > 1 {
				ui.Text(c, fmt.Sprintf("%d / %d", draft.step+1, total)).FontSize(11.5).FontWeight(550).
					FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
			}
			if !expiresAt.IsZero() {
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Icon(c, kubai.Clock()).FontSize(11).TextColor(p.IconMuted)
					ui.Text(c, expiresAt.Local().Format("15:04:05")).FontSize(11).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
				})
			}
		})
		if nonBlocking {
			ui.Text(c, s.tr("Agent keeps running in the background — reply anytime or skip.")).FontSize(11.5).TextColor(p.TextMuted)
		}
		if total > 1 {
			s.userInputStepBar(c, p, cardID, questions, draft, answered)
		}

		ready := total == 0
		if total == 0 {
			ui.Text(c, fallbackSummary).FontSize(13).TextColor(p.TextMuted).Selectable()
		} else {
			step := draft.step
			q := questions[step]
			bodyKey := fmt.Sprintf("uiq-%s-%d", cardID, step)
			body := ui.Column(c.Key(bodyKey)).FillWidth().MinWidth(0).Gap(7)
			if total > 1 {
				s.applyTabContentReveal(c, card, body, "question-reveal", bodyKey, step, sidePanelOpenDur, 8, true, s.reduceMotion(c))
			}
			body.Children(func() {
				showHeader := total == 1 && q.Header != ""
				if showHeader || q.isMulti() {
					ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
						if showHeader {
							ui.Text(c, q.Header).FontSize(11.5).FontWeight(560).TextColor(p.TextMuted)
						}
						if q.isMulti() {
							s.mpQuietBadge(c, p, s.tr("Multi-select"), false, false)
						}
					})
				}
				ui.Text(c, q.Question).FillWidth().FontSize(14.5).FontWeight(620).LineHeight(1.4).TextColor(p.Text)
				s.userInputAnswerFields(c, p, bodyKey, q, userInputQuestionID(q, step), draft)
			})
			ready = draft.hasAnswer(userInputQuestionID(q, step), q.isMulti())
		}

		ui.Row(c).FillWidth().Padding(9, 0, 0, 0).Gap(6).AlignItems(ui.Center).Wrap().
			BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
			skip := settingsGlassButton(c, p, cardID+"/decline", s.tr("Skip"), nil, false, false, false, nil)
			if onDecline != nil {
				onSingleActivation(skip, onDecline)
			}
			ui.Spacer(c)
			if draft.step > 0 {
				back := settingsGlassButton(c, p, cardID+"/prev", s.tr("Previous"), kubai.ChevronLeft(), false, false, false, nil)
				back.OnClick(func() { draft.step-- })
			}
			last := draft.step+1 >= total
			key, label, icon := cardID+"/next", s.tr("Next"), kubai.ChevronRight()
			if last {
				key, label, icon = cardID+"/submit", s.tr("Submit answer"), kubai.Check()
			}
			btn := ui.ButtonBase(c.Key(key)).Label(label).Height(28).Padding(0, 11).Gap(5).Center().
				Radius(radiusControl).Shrink(0).Disabled(!ready).Transition(p.Transition)
			stylePrimaryActionButton(btn, p, !ready, radiusControl)
			btn.Children(func() {
				ui.Text(c, label).FontSize(12).FontWeight(580).SingleLine()
				ui.Icon(c, icon).FontSize(12).Shrink(0)
			})
			if ready && !last {
				btn.OnClick(func() { draft.step++ })
			} else if ready && onSubmitAnswers != nil {
				onSingleActivation(btn, func() { onSubmitAnswers(buildUserInputAnswers(questions, draft)) })
			}
		})
	})
}

func (s *desktop) userInputStepBar(c *ui.Context, p palette, cardID string, questions []userInputQuestion, draft *userInputDraftState, answered int) {
	key := "ask-steps-" + cardID
	ui.Row(c).FillWidth().MinWidth(0).Gap(8).AlignItems(ui.Center).Children(func() {
		scroll := ui.ScrollHorizontal(c.Key(key + "-scroll")).Grow(1).MinWidth(0).Scrollbars(false)
		previous := ui.Local(scroll, "step", func() int { return draft.step })
		scroll.Children(func() {
			choices := make([]glassChoice, len(questions))
			for i, q := range questions {
				label := strings.TrimSpace(q.Header)
				if label == "" {
					label = strconv.Itoa(i + 1)
				}
				choices[i] = glassChoice{label: label, name: fmt.Sprintf(s.tr("Question %d"), i+1)}
				if draft.hasAnswer(userInputQuestionID(q, i), q.isMulti()) {
					choices[i].icon = kubai.Check()
				}
			}
			parts := ui.SegmentedBase(c.Key(key+"-track"), &draft.step, len(questions))
			parts.Track.Label(s.tr("Question"))
			renderGlassChoiceTrack(c, p, key, parts.Track, &draft.step, choices, func(i int) ui.Element {
				item := parts.Segment(i)
				if i == draft.step && i != *previous {
					item.ScrollIntoView()
				}
				return item
			})
		})
		*previous = draft.step
		ui.Text(c, fmt.Sprintf(s.tr("%d / %d answered"), answered, len(questions))).FontSize(11).FontFeatures("tnum").
			TextColor(p.TextMuted).SingleLine().Shrink(0)
	})
}

func (s *desktop) userInputAnswerFields(c *ui.Context, p palette, key string, q userInputQuestion, qid string, draft *userInputDraftState) {
	multi := q.isMulti()
	selected := draft.selected[qid]
	options := func() {
		for i, opt := range q.Options {
			ctx := c.Key(key + "-opt-" + strconv.Itoa(i))
			checked := selected == opt.Label
			var row ui.Element
			if multi {
				checked = draft.multi[qid][opt.Label]
				row = ui.CheckboxBase(ctx, &checked).OnChange(func() {
					if checked {
						if draft.multi[qid] == nil {
							draft.multi[qid] = make(map[string]bool)
						}
						draft.multi[qid][opt.Label] = true
					} else {
						delete(draft.multi[qid], opt.Label)
					}
				})
			} else {
				row = ui.RadioBase(ctx, &selected, opt.Label).OnChange(func() {
					draft.selected[qid], draft.custom[qid] = selected, ""
				})
			}
			row.Label(opt.Label).Description(opt.Description).FillWidth().MinWidth(0).MinHeight(30).Padding(6, 9).
				Gap(8).AlignItems(ui.Center).Justify(ui.Start).Radius(radiusControl).Cursor(ui.CursorPointer)
			if p.Dark {
				row.Background(ui.RGBA(255, 255, 255, 0.045))
			} else {
				row.Background(p.Surface.Alpha(0.68))
			}
			styleGlassOptionRow(row, p, checked, row.Hovered() || row.Pressed())
			if !checked && !row.Hovered() && !row.Pressed() {
				row.Border(1, p.BorderSubtle.Alpha(0.70))
			}
			if row.FocusVisible() {
				row.BorderColor(p.Focus)
			}
			row.Children(func() {
				if multi {
					nebulaCheckbox(c, p, checked)
				} else {
					mark := ui.Box(c).Size(15, 15).Radius(radiusPill).Center().Shrink(0).Border(1.5, p.BorderStrong)
					if checked {
						mark.BorderColor(p.Accent).Children(func() {
							ui.Box(c).Size(7, 7).Radius(radiusPill).Background(p.Accent)
						})
					}
				}
				ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
					ui.Text(c, opt.Label).FontSize(12.5).FontWeight(550).LineHeight(1.35).TextColor(p.Text)
					if opt.Description != "" {
						ui.Text(c, opt.Description).FontSize(11.5).LineHeight(1.35).TextColor(p.TextMuted)
					}
				})
			})
		}
	}
	if len(q.Options) > 0 {
		if multi {
			ui.Column(c).FillWidth().MinWidth(0).Gap(4).Children(options)
		} else {
			ui.RadioGroup(c, options).Label(q.Question).AlignItems(ui.Stretch).FillWidth().MinWidth(0).Gap(4)
		}
	}
	if q.IsOther || len(q.Options) == 0 {
		val := draft.custom[qid]
		placeholder := s.tr("Type your answer…")
		if len(q.Options) > 0 {
			placeholder = s.tr("Or type a custom answer…")
		}
		props := field.InputProps{Placeholder: placeholder}
		var input ui.Element
		if q.IsSecret {
			input = s.glassPasswordField(c, p, key+"-input", &val, props)
		} else {
			input = glassFieldInput(c.Key(key+"-input"), p, &val, props)
		}
		input.Label(placeholder).OnChange(func() {
			draft.custom[qid] = val
			if !multi && strings.TrimSpace(val) != "" {
				draft.selected[qid] = ""
			}
		})
	}
}
