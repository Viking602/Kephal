package ui

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"kephal/internal/ui/kubai"
)

type userInputCardState struct {
	draft    *userInputDraftState
	step     *ui.Signal[int]
	rev      *ui.Signal[uint64]
	selected map[string]*ui.Signal[string]
	multi    map[string]map[string]*ui.Signal[bool]
	custom   map[string]*ui.Signal[string]
}

func newUserInputCardState(questions []userInputQuestion) *userInputCardState {
	st := &userInputCardState{
		draft: &userInputDraftState{
			selected: make(map[string]string, len(questions)),
			multi:    make(map[string]map[string]bool, len(questions)),
			custom:   make(map[string]string, len(questions)),
		},
		step:     ui.NewSignal(0),
		rev:      ui.NewSignal[uint64](0),
		selected: make(map[string]*ui.Signal[string], len(questions)),
		multi:    make(map[string]map[string]*ui.Signal[bool], len(questions)),
		custom:   make(map[string]*ui.Signal[string], len(questions)),
	}
	for i, q := range questions {
		qid := userInputQuestionID(q, i)
		st.selected[qid] = ui.NewSignal("")
		st.custom[qid] = ui.NewSignal("")
		m := make(map[string]*ui.Signal[bool], len(q.Options))
		for _, opt := range q.Options {
			m[opt.Label] = ui.NewSignal(false)
		}
		st.multi[qid] = m
	}
	return st
}

func (st *userInputCardState) bump() {
	st.rev.Set(st.rev.Peek() + 1)
}

func (st *userInputCardState) selectedSig(qid string) *ui.Signal[string] {
	sig := st.selected[qid]
	if sig == nil {
		sig = ui.NewSignal(st.draft.selected[qid])
		st.selected[qid] = sig
	}
	return sig
}

func (st *userInputCardState) customSig(qid string) *ui.Signal[string] {
	sig := st.custom[qid]
	if sig == nil {
		sig = ui.NewSignal(st.draft.custom[qid])
		st.custom[qid] = sig
	}
	return sig
}

func (st *userInputCardState) multiSig(qid, label string) *ui.Signal[bool] {
	m := st.multi[qid]
	if m == nil {
		m = make(map[string]*ui.Signal[bool])
		st.multi[qid] = m
	}
	sig := m[label]
	if sig == nil {
		sig = ui.NewSignal(st.draft.multi[qid][label])
		m[label] = sig
	}
	return sig
}

func (s *desktop) renderUserInputCard(p palette, cardID string, questions []userInputQuestion,
	fallbackSummary string, expiresAt time.Time, nonBlocking bool, onDecline func(), onSubmitAnswers func(map[string][]string),
) {
	titleFn := func() string {
		_ = s.rxInit().language.Get()
		if nonBlocking {
			return s.tr("Async question")
		}
		return s.tr("Input requested")
	}
	card := ui.Column().Key("user-input-"+cardID).Role(ui.RoleGroup).Label(titleFn).Style(
		style.Width(style.Fill),
		style.MinWidth(0),
		style.Padding(12, 14),
		style.Gap(9),
		style.Radius(radiusCard),
		style.Overflow(style.Clip),
		style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.BorderColor(floatingDockGlassBorder(p)),
				style.Shadow(style.BoxShadow{X: 0, Y: 8, Blur: 28, Spread: 0, Color: floatingDockGlassShadow(p)}),
			)
		}),
	).MaterialFunc(func() ui.Material {
		return floatingApprovalGlassMaterial(s.pal())
	})

	state := newUserInputCardState(questions)
	total := len(questions)
	curStepFn := func() int {
		if total <= 0 {
			return 0
		}
		return max(0, min(state.step.Get(), total-1))
	}
	answeredCountFn := func() int {
		_ = state.rev.Get()
		n := 0
		for i, q := range questions {
			if state.draft.hasAnswer(userInputQuestionID(q, i), q.isMulti()) {
				n++
			}
		}
		return n
	}
	readyFn := func() bool {
		if total == 0 {
			return true
		}
		_ = state.rev.Get()
		step := curStepFn()
		q := questions[step]
		return state.draft.hasAnswer(userInputQuestionID(q, step), q.isMulti())
	}

	card.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
			ui.Box().Style(
				style.Width(24),
				style.Height(24),
				style.Radius(radiusBadge),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
				style.Background(s.palColor(func(p palette) style.Color { return p.AccentSurface })),
			).Children(func() {
				ui.Icon(kubai.CircleHelp()).Style(
					style.FontSize(14),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				)
			})
			ui.Text(titleFn).Style(
				style.FontSize(13),
				style.FontWeight(620),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true),
			)
			if nonBlocking {
				s.mpQuietBadge(p, s.tr("Non-blocking"), false, false)
			}
			ui.Spacer()
			if total > 1 {
				ui.Text(func() string {
					return fmt.Sprintf("%d / %d", curStepFn()+1, total)
				}).Style(
					style.FontSize(11.5),
					style.FontWeight(550),
					style.FontFeatures("tnum"),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
				)
			}
			if !expiresAt.IsZero() {
				ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Icon(kubai.Clock()).Style(
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
					)
					ui.Text(expiresAt.Local().Format("15:04:05")).Style(
						style.FontSize(11),
						style.FontFeatures("tnum"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true),
					)
				})
			}
		})
		if nonBlocking {
			ui.Text(s.trSig("Agent keeps running in the background — reply anytime or skip.")).Style(
				style.FontSize(11.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			)
		}
		if total > 1 {
			s.userInputStepBar(cardID, questions, state, answeredCountFn)
		}

		if total == 0 {
			ui.Text(fallbackSummary).Style(
				style.FontSize(13),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			).Selectable()
		} else {
			bodyStage := ui.Column().Key("uiq-stage-"+cardID).Style(style.Width(style.Fill), style.MinWidth(0))
			if total > 1 {
				s.applyTabContentReveal(
					bodyStage,
					"question-reveal-"+cardID,
					func() string { return fmt.Sprintf("uiq-%s-%d", cardID, curStepFn()) },
					curStepFn,
					sidePanelOpenDur,
					8,
					true,
					s.reduceMotion,
				)
			}
			bodyStage.Children(func() {
				ui.DynamicOn(curStepFn, func(step int) {
					q := questions[step]
					bodyKey := fmt.Sprintf("uiq-%s-%d", cardID, step)
					ui.Column().Key(bodyKey).Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(7)).Children(func() {
						showHeader := total == 1 && q.Header != ""
						if showHeader || q.isMulti() {
							ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
								if showHeader {
									ui.Text(q.Header).Style(
										style.FontSize(11.5),
										style.FontWeight(560),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									)
								}
								if q.isMulti() {
									s.mpQuietBadge(s.palPeek(), s.tr("Multi-select"), false, false)
								}
							})
						}
						ui.Text(q.Question).Style(
							style.Width(style.Fill),
							style.FontSize(14.5),
							style.FontWeight(620),
							style.LineHeight(1.4),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						s.userInputAnswerFields(bodyKey, q, userInputQuestionID(q, step), state)
					})
				})
			})
		}

		ui.Row().Style(
			style.Width(style.Fill),
			style.Padding(9, 0, 0, 0),
			style.Gap(6),
			style.Align(style.Center),
			style.Wrap(true),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(1, 0, 0, 0),
		).Children(func() {
			skip := settingsGlassButton(s.palPeek(), cardID+"/decline", s.tr("Skip"), nil, false, false, false, nil)
			if onDecline != nil {
				onSingleActivation(skip, onDecline)
			}
			ui.Spacer()
			ui.Show(func() bool { return curStepFn() > 0 }, func() {
				back := settingsGlassButton(s.palPeek(), cardID+"/prev", s.tr("Previous"), kubai.ChevronLeft(), false, false, false, nil)
				back.OnClick(func() {
					cur := state.step.Peek()
					if cur > 0 {
						state.draft.step = cur - 1
						state.step.Set(cur - 1)
					}
				})
			})
			isLastFn := func() bool { return curStepFn()+1 >= total }
			ui.Show(isLastFn, func() {
				disabledFn := func() bool { return !readyFn() }
				btn := ui.ButtonBase().Key(cardID + "/submit").Label(s.trSig("Submit answer")).
					Style(
						style.Height(28),
						style.Padding(0, 11),
						style.Gap(5),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.Radius(radiusControl),
						style.NoShrink(true),
						s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
					).
					Disabled(disabledFn)
				stylePrimaryActionButton(btn, s.pal, disabledFn, radiusControl)
				btn.Children(func() {
					ui.Text(s.trSig("Submit answer")).Style(style.FontSize(12), style.FontWeight(580), style.SingleLine(true))
					ui.Icon(kubai.Check()).Style(style.FontSize(12), style.NoShrink(true))
				})
				if onSubmitAnswers != nil {
					onSingleActivation(btn, func() {
						if readyFn() {
							onSubmitAnswers(buildUserInputAnswers(questions, state.draft))
						}
					})
				}
			}, func() {
				disabledFn := func() bool { return !readyFn() }
				btn := ui.ButtonBase().Key(cardID + "/next").Label(s.trSig("Next")).
					Style(
						style.Height(28),
						style.Padding(0, 11),
						style.Gap(5),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.Radius(radiusControl),
						style.NoShrink(true),
						s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
					).
					Disabled(disabledFn)
				stylePrimaryActionButton(btn, s.pal, disabledFn, radiusControl)
				btn.Children(func() {
					ui.Text(s.trSig("Next")).Style(style.FontSize(12), style.FontWeight(580), style.SingleLine(true))
					ui.Icon(kubai.ChevronRight()).Style(style.FontSize(12), style.NoShrink(true))
				})
				btn.OnClick(func() {
					if readyFn() {
						next := min(state.step.Peek()+1, max(0, total-1))
						state.draft.step = next
						state.step.Set(next)
					}
				})
			})
		})
	})
}

func (s *desktop) userInputStepBar(cardID string, questions []userInputQuestion, state *userInputCardState, answeredCountFn func() int) {
	key := "ask-steps-" + cardID
	ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(8), style.Align(style.Center)).Children(func() {
		scroll := ui.ScrollView().Style(style.Direction(style.Horizontal), style.Overflow(style.ScrollX), style.Grow(1), style.MinWidth(0)).Key(key + "-scroll").Scrollbars(false)
		answeredMaskFn := func() string {
			_ = state.rev.Get()
			_ = s.rxInit().language.Get()
			var b strings.Builder
			b.Grow(len(questions) + 4)
			b.WriteString(s.prefs.Language)
			b.WriteByte(':')
			for i, q := range questions {
				if state.draft.hasAnswer(userInputQuestionID(q, i), q.isMulti()) {
					b.WriteByte('1')
				} else {
					b.WriteByte('0')
				}
			}
			return b.String()
		}
		scroll.Children(func() {
			ui.DynamicOn(answeredMaskFn, func(_ string) {
				choices := make([]glassChoice, len(questions))
				for i, q := range questions {
					label := strings.TrimSpace(q.Header)
					if label == "" {
						label = strconv.Itoa(i + 1)
					}
					choices[i] = glassChoice{label: label, name: fmt.Sprintf(s.tr("Question %d"), i+1)}
					if state.draft.hasAnswer(userInputQuestionID(q, i), q.isMulti()) {
						choices[i].icon = kubai.Check()
					}
				}
				parts := ui.SegmentedBase(state.step)
				parts.Group.Key(key + "-track").Label(s.trSig("Question"))
				segs := make([]ui.Element, 0, len(choices))
				renderGlassChoiceTrack(s.pal, key, parts.Group, state.step, choices, func() ui.Element {
					item := parts.Segment()
					segs = append(segs, item)
					return item
				})
				ui.Watch(state.step.Get, func(cur, prev int) {
					state.draft.step = cur
					if cur != prev && cur >= 0 && cur < len(segs) {
						segs[cur].ScrollIntoView(ui.ScrollIntoViewOptions{})
					}
				})
			})
		})
		ui.Text(func() string {
			_ = s.rxInit().language.Get()
			return fmt.Sprintf(s.tr("%d / %d answered"), answeredCountFn(), len(questions))
		}).Style(
			style.FontSize(11),
			style.FontFeatures("tnum"),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			style.SingleLine(true),
			style.NoShrink(true),
		)
	})
}

func (s *desktop) userInputAnswerFields(key string, q userInputQuestion, qid string, state *userInputCardState) {
	multi := q.isMulti()
	selectedSig := state.selectedSig(qid)
	customSig := state.customSig(qid)

	options := func() {
		for i, opt := range q.Options {
			opt := opt
			optKey := key + "-opt-" + strconv.Itoa(i)
			var row ui.Element
			var checkedFn func() bool
			if multi {
				checkedSig := state.multiSig(qid, opt.Label)
				checkedFn = checkedSig.Get
				row = ui.CheckboxBase(checkedSig).Key(optKey).OnChange(func() {
					if checkedSig.Peek() {
						if state.draft.multi[qid] == nil {
							state.draft.multi[qid] = make(map[string]bool)
						}
						state.draft.multi[qid][opt.Label] = true
					} else {
						delete(state.draft.multi[qid], opt.Label)
					}
					state.bump()
				})
			} else {
				checkedFn = func() bool { return selectedSig.Get() == opt.Label }
				row = ui.RadioBase(selectedSig, opt.Label).Key(optKey).OnChange(func() {
					state.draft.selected[qid] = selectedSig.Peek()
					state.draft.custom[qid] = ""
					customSig.Set("")
					state.bump()
				})
			}
			row.Label(opt.Label).Description(opt.Description).Style(
				style.Width(style.Fill),
				style.MinWidth(0),
				style.MinHeight(30),
				style.Padding(6, 9),
				style.Gap(8),
				style.Align(style.Center),
				style.Justify(style.Start),
				style.Radius(radiusControl),
				style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					baseBg := p.Surface.Alpha(0.68)
					if p.Dark {
						baseBg = style.RGBA(255, 255, 255, 0.045)
					}
					return style.Of(
						style.Background(baseBg),
						style.BorderColor(p.BorderSubtle.Alpha(0.70)),
						style.FocusVisible(style.BorderColor(p.Focus)),
					)
				}),
			)
			styleGlassOptionRow(row, s.pal, checkedFn)
			row.Children(func() {
				if multi {
					nebulaCheckbox(s.pal, checkedFn)
				} else {
					mark := ui.Box().Style(
						style.Width(15),
						style.Height(15),
						style.Radius(radiusPill),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.NoShrink(true),
						style.BorderWidth(1.5),
						style.BorderColor(func() style.Color {
							p := s.pal()
							if checkedFn() {
								return p.Accent
							}
							return p.BorderStrong
						}),
					)
					mark.Children(func() {
						ui.Show(checkedFn, func() {
							ui.Box().Style(
								style.Width(7),
								style.Height(7),
								style.Radius(radiusPill),
								style.Background(s.palColor(func(p palette) style.Color { return p.Accent })),
							)
						})
					})
				}
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
					ui.Text(opt.Label).Style(
						style.FontSize(12.5),
						style.FontWeight(550),
						style.LineHeight(1.35),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					)
					if opt.Description != "" {
						ui.Text(opt.Description).Style(
							style.FontSize(11.5),
							style.LineHeight(1.35),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					}
				})
			})
		}
	}
	if len(q.Options) > 0 {
		if multi {
			ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(4)).Children(options)
		} else {
			ui.RadioGroup(options).Label(q.Question).Style(style.Align(style.Stretch), style.Width(style.Fill), style.MinWidth(0), style.Gap(4))
		}
	}
	if q.IsOther || len(q.Options) == 0 {
		placeholder := s.tr("Type your answer…")
		if len(q.Options) > 0 {
			placeholder = s.tr("Or type a custom answer…")
		}
		props := field.InputProps{Placeholder: placeholder}
		var input *ui.TextInputElement
		if q.IsSecret {
			input = s.glassPasswordField(key+"-input", customSig, props)
		} else {
			input = glassFieldInput(s.pal, customSig, props)
			input.Key(key + "-input")
		}
		input.Label(placeholder).OnChange(func() {
			val := customSig.Peek()
			state.draft.custom[qid] = val
			if !multi && strings.TrimSpace(val) != "" {
				state.draft.selected[qid] = ""
				selectedSig.Set("")
			}
			state.bump()
		})
	}
}
