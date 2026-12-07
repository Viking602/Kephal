package ui

import (
	"fmt"
	"sort"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

type handoffView struct {
	open                            bool
	source, target                  string
	title, request, contract, check string
	wake                            bool
	review                          bool
	reviewerModel                   string
}

func (s *desktop) targets(from domain.Thread) ([]string, map[string]string) {
	var choices []string
	ids := make(map[string]string)
	for _, t := range s.snapshot.Threads {
		if t.ProjectID == from.ProjectID || t.TaskID != "" {
			continue
		}
		label := s.projectFor(t.ProjectID).Name + " / " + t.Title + " · " + t.ID[:min(6, len(t.ID))]
		choices = append(choices, label)
		ids[label] = t.ID
	}
	if from.ID != "" && from.Runtime == "codex" && s.probes["claude"].Available {
		label := s.tr("This session with Claude review")
		choices = append(choices, label)
		ids[label] = from.ID
	}
	sort.Strings(choices)
	return choices, ids
}

func taskTagColor(state domain.TaskState) display.TagColor {
	switch state {
	case domain.TaskAccepted:
		return display.TagSuccess
	case domain.TaskReady:
		return display.TagInfo
	case domain.TaskImplementing, domain.TaskVerifying, domain.TaskReviewing:
		return display.TagProcessing
	case domain.TaskBlocked, domain.TaskReconcile:
		return display.TagWarning
	case domain.TaskCancelled:
		return display.TagGray
	default:
		return display.TagGray
	}
}

func (s *desktop) tasks(_ palette, thread domain.Thread) {
	rx := s.rxInit()

	ui.Row().Style(
		style.Padding(8, 12), style.Gap(8), style.Align(style.Center), style.NoShrink(true),
		style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
	).Children(func() {
		ui.Text(func() string {
			_ = rx.language.Get()
			return fmt.Sprintf("%s · %d", s.tr("Handoffs"), len(rx.tasks.Get()))
		}).Style(
			style.FontSize(12), style.FontWeight(560),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			style.Grow(1),
		)
		delegateDisabled := func() bool {
			_ = rx.threads.Get()
			_ = rx.probesRev.Get()
			tgs, _ := s.targets(thread)
			return len(tgs) == 0 || thread.TaskID != "" || !rx.connected.Get()
		}
		openDelegate := func() {
			tgs, _ := s.targets(thread)
			if len(tgs) == 0 {
				return
			}
			s.handoff = handoffView{open: true, source: thread.ID, target: tgs[0]}
			s.setHandoffOpen(true)
			s.bumpHandoff()
		}
		ui.Show(func() bool { return s.pal().Nebula }, func() {
			nebulaGradientButton(s.pal, "open-handoff", s.trSig("Delegate task"), kubai.GitPullRequest(), 26, delegateDisabled, openDelegate)
		}, func() {
			lobeBtn(s.pal, "open-handoff", s.trSig("Delegate task"), btnOpts{
				Variant:    action.Primary,
				Size:       ltheme.Small,
				Icon:       kubai.GitPullRequest(),
				DisabledFn: delegateDisabled,
			}).OnClick(openDelegate)
		})
	})

	ui.ScrollView().Style(style.Grow(1), style.MinHeight(0), style.Padding(10, 12)).Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
			ui.Dynamic(func() {
				taskList := rx.tasks.Get()
				_ = rx.threads.Get()
				_ = rx.projects.Get()
				_ = rx.language.Get()
				_ = rx.probesRev.Get()
				isNebula := s.pal().Nebula
				targets, _ := s.targets(thread)
				if len(taskList) == 0 {
					desc := s.tr("No handoffs yet.")
					if len(targets) == 0 {
						desc = s.tr("Create a session in another project to hand off work.")
					}
					if isNebula {
						nebulaEmptyState(s.pal, kubai.GitPullRequest(), s.tr("Handoffs"), desc, "", nil)
					} else {
						display.Empty(display.EmptyProps{
							Icon:        kubai.GitPullRequest(),
							Title:       s.tr("Handoffs"),
							Description: desc,
						})
					}
					return
				}
				for _, item := range taskList {
					task := item
					worker, hasWorker := s.thread(task.WorkerThreadID)
					source, hasSource := s.thread(task.SourceThreadID)
					tileColors := func(p palette) (bg, bd, fg style.Color) {
						switch task.State {
						case domain.TaskAccepted, domain.TaskReady:
							return p.SuccessSurface, p.Success.Alpha(0.24), p.Success
						case domain.TaskBlocked, domain.TaskReconcile:
							return p.WarningSurface, p.Warning.Alpha(0.24), p.Warning
						case domain.TaskCancelled:
							return p.SurfaceHover, p.BorderSubtle, p.TextMuted
						default:
							return p.AccentSurface, p.Accent.Alpha(0.24), p.Accent
						}
					}
					cardRad := float32(10)
					if isNebula {
						cardRad = 12
					}
					ui.Column().Key(task.ID).Style(
						style.Padding(11, 13), style.Radius(cardRad), style.Gap(8),
						style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							cardBg := p.SurfaceRaised
							cardBorder := p.BorderSubtle
							if p.Nebula {
								cardBg = p.Surface
								cardBorder = p.Border
								if task.State == domain.TaskReady {
									cardBorder = p.Success.Alpha(0.38)
								} else if task.State == domain.TaskImplementing || task.State == domain.TaskVerifying || task.State == domain.TaskReviewing {
									cardBorder = p.Accent.Alpha(0.36)
								}
							}
							return style.Of(style.Background(cardBg), style.BorderColor(cardBorder))
						}),
					).Children(func() {
						ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
							ui.Box().Style(
								style.Width(24), style.Height(24), style.Radius(7),
								style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
								style.BorderWidth(1),
								s.palStyle(func(p palette) style.Attr {
									bg, bd, _ := tileColors(p)
									return style.Of(style.Background(bg), style.BorderColor(bd))
								}),
							).Children(func() {
								ui.Icon(kubai.Bot()).Style(
									style.FontSize(12.5),
									style.TextColor(s.palColor(func(p palette) style.Color {
										_, _, fg := tileColors(p)
										return fg
									})),
								)
							})
							ui.Text(task.Title).Style(
								style.FontSize(13), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
							)
							if isNebula {
								_, _, fg := tileColors(s.pal())
								nebulaStatusPill(s.taskStatus(task.State), fg)
							} else {
								display.Tag(s.taskStatus(task.State), display.TagProps{
									Color: taskTagColor(task.State),
									Size:  ltheme.Small,
									Round: true,
								})
							}
						})

						// Source -> Target project handoff strip (Spec 5.8, 29-collaboration-tasks)
						if isNebula && (hasSource || hasWorker) {
							srcProj := s.projectFor(source.ProjectID)
							dstProj := s.projectFor(worker.ProjectID)
							if srcProj.Name != "" || dstProj.Name != "" {
								ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
									if srcProj.Name != "" {
										projectBadge(srcProj, func() bool { return s.pal().Dark }, 16)
										ui.Text(srcProj.Name).Style(
											style.FontSize(11), style.FontWeight(540),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									}
									ui.Icon(kubai.ArrowRight()).Style(
										style.FontSize(11),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.NoShrink(true),
									)
									if dstProj.Name != "" {
										projectBadge(dstProj, func() bool { return s.pal().Dark }, 16)
										ui.Text(dstProj.Name).Style(
											style.FontSize(11), style.FontWeight(540),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true),
										)
									}
								})
							}
						}

						// 5-stage Nebula pipeline indicator (Spec 5.8: 已排队 → 实现中 → 验证中 → 审查中 → 待接收)
						if isNebula {
							s.taskPipelineStrip(task.State)
						}

						if hasWorker || task.ReviewerThreadID != "" {
							ui.Row().Style(style.Wrap(true), style.Gap(6), style.Align(style.Center)).Children(func() {
								if hasWorker && worker.Runtime != "" {
									ui.Row().Style(
										style.Height(20), style.Padding(0, 6), style.Gap(4), style.Radius(5),
										style.Align(style.Center), style.BorderWidth(1),
										s.palStyle(func(p palette) style.Attr {
											return style.Of(style.Background(p.SurfaceHover), style.BorderColor(p.BorderSubtle))
										}),
									).Children(func() {
										runtimeLogo(worker.Runtime, 11)
										ui.Text(runtimeName(worker.Runtime)).Style(
											style.FontSize(10.5), style.FontWeight(500),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									})
								}
								if task.ReviewerThreadID != "" {
									ui.Row().Style(
										style.Height(20), style.Padding(0, 6), style.Gap(4), style.Radius(5),
										style.Align(style.Center), style.BorderWidth(1),
										s.palStyle(func(p palette) style.Attr {
											return style.Of(style.Background(p.SurfaceHover), style.BorderColor(p.BorderSubtle))
										}),
									).Children(func() {
										runtimeLogo("claude", 11)
										ui.Textf("Claude · %s %d", s.tr("Attempt"), task.Attempt).Style(
											style.FontSize(10.5),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									})
								}
							})
						}

						if task.Detail != "" {
							ui.Text(task.Detail).Style(
								style.FontSize(12), style.LineHeight(1.45),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							).Selectable()
						}

						if task.ContractDigest != "" || task.EvidenceID != "" {
							ui.Row().Style(style.Wrap(true), style.Gap(6)).Children(func() {
								if task.ContractDigest != "" {
									ui.Text(s.tr("Contract revision 1")+" · "+task.ContractDigest[:min(8, len(task.ContractDigest))]).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(10.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.Padding(2, 6), style.Radius(5),
										style.Background(s.palColor(func(p palette) style.Color { return p.Surface })),
									)
								}
								if task.EvidenceID != "" {
									ui.Text(s.tr("Evidence")+" "+task.EvidenceID[:min(12, len(task.EvidenceID))]).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(10.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.Padding(2, 6), style.Radius(5),
										style.Background(s.palColor(func(p palette) style.Color { return p.Surface })),
									).Selectable()
								}
							})
						}

						ui.Row().Style(style.Wrap(true), style.Gap(6)).Children(func() {
							if task.State == domain.TaskReady {
								if isNebula {
									nebulaGradientButton(s.pal, "accept-"+task.ID, s.tr("Accept handoff"), kubai.Check(), 26, false, func() {
										s.call("task.accept", app.TaskParams{ID: task.ID}, nil, nil)
									})
								} else {
									lobeBtn(s.pal, "accept-"+task.ID, s.tr("Accept handoff"), btnOpts{
										Variant: action.Primary,
										Size:    ltheme.Small,
										Icon:    kubai.Check(),
									}).OnClick(func() {
										s.call("task.accept", app.TaskParams{ID: task.ID}, nil, nil)
									})
								}
							}
							if hasWorker && worker.ID != thread.ID {
								if isNebula {
									nebulaSecondaryButton(s.pal, "worker-"+task.ID, s.tr("Open worker"), nil, 26, false, func() {
										s.selectThread(worker)
									})
								} else {
									lobeBtn(s.pal, "worker-"+task.ID, s.tr("Open worker"), btnOpts{
										Variant: action.Default,
										Size:    ltheme.Small,
									}).OnClick(func() { s.selectThread(worker) })
								}
							}
							if task.ReviewID != "" {
								if isNebula {
									nebulaSecondaryButton(s.pal, "review-"+task.ID, s.tr("View review"), nil, 26, false, func() {
										s.openReview(task.ReviewID)
									})
								} else {
									lobeBtn(s.pal, "review-"+task.ID, s.tr("View review"), btnOpts{
										Variant: action.Default,
										Size:    ltheme.Small,
									}).OnClick(func() { s.openReview(task.ReviewID) })
								}
							}
						})
					})
				}
			})
		})
	})
}

func (s *desktop) taskPipelineStrip(state domain.TaskState) {
	stages := []struct {
		label string
		step  int
	}{
		{s.tr("Queued stage"), 0},
		{s.tr("Implementing stage"), 1},
		{s.tr("Verifying stage"), 2},
		{s.tr("Reviewing stage"), 3},
		{s.tr("Ready stage"), 4},
	}
	activeStep := 0
	allDone := false
	switch state {
	case domain.TaskQueued:
		activeStep = 0
	case domain.TaskImplementing:
		activeStep = 1
	case domain.TaskVerifying:
		activeStep = 2
	case domain.TaskReviewing:
		activeStep = 3
	case domain.TaskReady:
		activeStep = 4
	case domain.TaskAccepted:
		activeStep = 5
		allDone = true
	default:
		activeStep = -1
	}
	ui.Row().Style(style.Width(style.Fill), style.Gap(3), style.Align(style.Center)).Children(func() {
		for _, stage := range stages {
			st := stage
			done := allDone || (activeStep >= 0 && st.step < activeStep)
			cur := !allDone && activeStep == st.step
			ui.Column().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Gap(3)).Children(func() {
				if cur {
					bar := ui.Box().Style(style.Width(style.Fill), style.Height(3), style.Radius(1.5))
					ui.Effect(func() {
						_ = s.pal()
						bar.Repaint()
					})
					bar.Draw(func(pt *ui.Painter, r ui.Rect) {
						p := s.palPeek()
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 90,
							Stops: []ui.GradientStop{
								{Color: p.SendGrad[0], At: 0},
								{Color: p.SendGrad[1], At: 1},
							},
						}, 1.5)
					})
				} else {
					ui.Box().Style(
						style.Width(style.Fill), style.Height(3), style.Radius(1.5),
						style.Background(s.palColor(func(p palette) style.Color {
							if done {
								return p.Success
							}
							return p.BorderSubtle
						})),
					)
				}
				ui.Text(st.label).Style(
					style.FontSize(9.5), style.FontWeight(480),
					style.TextColor(s.palColor(func(p palette) style.Color {
						if done {
							return p.TextMuted
						}
						if cur {
							return p.Accent
						}
						return p.TextSubtle
					})),
					style.SingleLine(true), style.Ellipsis("…"),
				)
			})
		}
	})
}

func (s *desktop) thread(id string) (domain.Thread, bool) {
	for _, t := range s.snapshot.Threads {
		if t.ID == id {
			return t, true
		}
	}
	return domain.Thread{}, false
}

func (s *desktop) handoffDialog() {
	rx := s.rxInit()
	h := &s.handoff
	ui.Watch(rx.handoffOpen.Get, func(on, _ bool) {
		h.open = on
	})

	liquidModalDialog("handoff-modal", rx.handoffOpen, s.trSig("Delegate task"), 520, s.pal, s.themeWaveActive, s.trSig("Close"), func() {
		targetSig := ui.NewSignal(h.target)
		titleSig := ui.NewSignal(h.title)
		requestSig := ui.NewSignal(h.request)
		contractSig := ui.NewSignal(h.contract)
		checkSig := ui.NewSignal(h.check)
		wakeSig := ui.NewSignal(h.wake)
		reviewSig := ui.NewSignal(h.review)
		reviewerModelSig := ui.NewSignal(h.reviewerModel)

		ui.Watch(rx.handoffRev.Get, func(_, _ uint64) {
			targetSig.Set(h.target)
			titleSig.Set(h.title)
			requestSig.Set(h.request)
			contractSig.Set(h.contract)
			checkSig.Set(h.check)
			wakeSig.Set(h.wake)
			reviewSig.Set(h.review)
			reviewerModelSig.Set(h.reviewerModel)
		})
		ui.Watch(targetSig.Get, func(v, _ string) { h.target = v })
		ui.Watch(titleSig.Get, func(v, _ string) { h.title = v })
		ui.Watch(requestSig.Get, func(v, _ string) { h.request = v })
		ui.Watch(contractSig.Get, func(v, _ string) { h.contract = v })
		ui.Watch(checkSig.Get, func(v, _ string) { h.check = v })
		ui.Watch(wakeSig.Get, func(v, _ bool) { h.wake = v })
		ui.Watch(reviewSig.Get, func(v, _ bool) { h.review = v })
		ui.Watch(reviewerModelSig.Get, func(v, _ string) { h.reviewerModel = v })

		optionsFn := func() []field.SelectOption {
			_ = rx.handoffRev.Get()
			_ = rx.threads.Get()
			_ = rx.probesRev.Get()
			_ = rx.language.Get()
			source, _ := s.thread(h.source)
			choices, ids := s.targets(source)
			opts := make([]field.SelectOption, 0, len(choices))
			for _, ch := range choices {
				icon := kubai.GitBranch()
				if th, ok := s.thread(ids[ch]); ok {
					icon = aiBrandSVG(th.Runtime, false)
				}
				opts = append(opts, field.SelectOption{Value: ch, Label: ch, Icon: icon})
			}
			return opts
		}

		canReviewFn := func() bool {
			_ = rx.handoffRev.Get()
			_ = rx.threads.Get()
			_ = rx.probesRev.Get()
			source, _ := s.thread(h.source)
			_, ids := s.targets(source)
			selected, _ := s.thread(ids[targetSig.Get()])
			return selected.Runtime == "codex" && s.probes["claude"].Available
		}

		isDifferentSourceFn := func() bool {
			_ = rx.handoffRev.Get()
			_ = rx.threads.Get()
			source, _ := s.thread(h.source)
			_, ids := s.targets(source)
			selected, _ := s.thread(ids[targetSig.Get()])
			return selected.ID != source.ID
		}

		useReviewFn := func() bool {
			return !isDifferentSourceFn() || reviewSig.Get()
		}

		submitDisabled := func() bool {
			_ = rx.handoffRev.Get()
			_ = rx.threads.Get()
			source, _ := s.thread(h.source)
			_, ids := s.targets(source)
			return ids[targetSig.Get()] == "" ||
				strings.TrimSpace(titleSig.Get()) == "" ||
				strings.TrimSpace(requestSig.Get()) == "" ||
				strings.TrimSpace(checkSig.Get()) == ""
		}

		doSubmit := func() {
			source, _ := s.thread(h.source)
			_, ids := s.targets(source)
			selected, _ := s.thread(ids[targetSig.Peek()])
			canRev := selected.Runtime == "codex" && s.probes["claude"].Available
			useRev := selected.ID == source.ID || reviewSig.Peek()
			req := app.DelegateParams{
				SourceThreadID: h.source,
				TargetThreadID: ids[targetSig.Peek()],
				Title:          titleSig.Peek(),
				Request:        requestSig.Peek(),
				Contract:       contractSig.Peek(),
				Check:          checkSig.Peek(),
				WakeSource:     wakeSig.Peek(),
				Review:         canRev && useRev,
				ReviewerModel:  reviewerModelSig.Peek(),
			}
			s.setHandoffOpen(false)
			s.call("task.delegate", req, nil, func(err error) {
				if err != nil {
					s.setHandoffOpen(true)
				}
			})
		}

		ui.Column().Style(style.Gap(12)).Children(func() {
			ui.Column().Style(style.Gap(5)).Children(func() {
				fieldLabel(s.pal, s.trSig("Target session"))
				glassSelectField(s.pal, targetSig, s.tr("Target session"), optionsFn).Key("handoff-target")
			})
			ui.Column().Style(style.Gap(5)).Children(func() {
				fieldLabel(s.pal, s.trSig("Task title"))
				glassFieldInput(s.pal, titleSig, field.InputProps{
					Placeholder: s.tr("Task title"),
				}).Key("handoff-title").Label(s.trSig("Task title"))
			})
			ui.Column().Style(style.Gap(5)).Children(func() {
				fieldLabel(s.pal, s.trSig("Requirements and acceptance criteria"))
				glassFieldTextArea(s.pal, requestSig, field.TextAreaProps{
					Placeholder: s.tr("Requirements and acceptance criteria"),
					MinRows:     3,
					MaxRows:     6,
				}).Key("handoff-request").Label(s.trSig("Requirements and acceptance criteria"))
			})
			ui.Column().Style(style.Gap(5)).Children(func() {
				fieldLabel(s.pal, s.trSig("Contract (optional)"))
				glassFieldTextArea(s.pal, contractSig, field.TextAreaProps{
					Placeholder: s.tr("Contract (optional)"),
					MinRows:     2,
					MaxRows:     5,
				}).Key("handoff-contract").Label(s.trSig("Contract (optional)"))
			})
			ui.Column().Style(style.Gap(5)).Children(func() {
				fieldLabel(s.pal, s.trSig("Verification command"))
				glassFieldInput(s.pal, checkSig, field.InputProps{
					Placeholder: "go test ./...",
					Prefix:      kubai.Terminal(),
				}).Key("handoff-check").Label(s.trSig("Verification command")).Style(
					style.Font(func() string { return s.pal().CodeFont }),
				)
			})

			ui.Show(canReviewFn, func() {
				ui.Show(isDifferentSourceFn, func() {
					ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
						glassCheckbox(s.pal, reviewSig, s.trSig("Require Claude review"))
						runtimeLogo("claude", 14)
					})
				})
				ui.Show(useReviewFn, func() {
					ui.Column().Style(style.Gap(5)).Children(func() {
						fieldLabel(s.pal, s.trSig("Claude model (optional)"))
						glassFieldInput(s.pal, reviewerModelSig, field.InputProps{
							Placeholder: s.tr("Claude model (optional)"),
						}).Key("handoff-reviewer-model").Label(s.trSig("Claude model (optional)"))
					})
				})
			})

			glassCheckbox(s.pal, wakeSig, s.trSig("Continue source session after verification"))

			ui.Row().Style(style.Gap(8), style.Justify(style.End), style.Padding(4, 0, 0, 0)).Children(func() {
				ui.Show(func() bool { return s.pal().Nebula }, func() {
					nebulaSecondaryButton(s.pal, "handoff-cancel", s.trSig("Cancel"), nil, 30, false, func() { s.setHandoffOpen(false) })
					nebulaGradientButton(s.pal, "handoff-send", s.trSig("Delegate task"), kubai.GitPullRequest(), 30, submitDisabled, doSubmit)
				}, func() {
					lobeBtn(s.pal, "handoff-cancel", s.trSig("Cancel"), btnOpts{Variant: action.Default}).
						OnClick(func() { s.setHandoffOpen(false) })
					lobeBtn(s.pal, "handoff-send", s.trSig("Delegate task"), btnOpts{
						Variant:    action.Primary,
						Icon:       kubai.GitPullRequest(),
						DisabledFn: submitDisabled,
					}).OnClick(doSubmit)
				})
			})
		})
	})
}

var taskLabels = map[domain.TaskState]string{
	domain.TaskQueued: "Queued", domain.TaskImplementing: "Implementing", domain.TaskVerifying: "Verifying",
	domain.TaskReady: "Ready for acceptance", domain.TaskAccepted: "Accepted", domain.TaskBlocked: "Blocked",
	domain.TaskCancelled: "Cancelled", domain.TaskReconcile: "Needs reconciliation",
	domain.TaskReviewing: "In review",
}

func (s *desktop) openReview(id string) {
	if s.ctx == nil {
		return
	}
	go func() {
		var review domain.Review
		err := s.client.Call(s.ctx, "review.get", "", app.TaskParams{ID: id}, &review)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.review = review
			s.setReviewOpen(true)
		})
	}()
}

func (s *desktop) reviewDialog() {
	rx := s.rxInit()
	ui.Watch(rx.reviewOpen.Get, func(on, _ bool) {
		s.reviewOpen = on
	})

	liquidModalDialog("review-modal", rx.reviewOpen, s.trSig("Claude review"), 540, s.pal, s.themeWaveActive, s.trSig("Close"), func() {
		review := s.review
		verdictColor := display.TagGray
		switch review.Verdict.Decision {
		case "accepted":
			verdictColor = display.TagSuccess
		case "revision_requested":
			verdictColor = display.TagWarning
		case "blocked":
			verdictColor = display.TagError
		}
		ui.Column().Style(style.Gap(12)).Children(func() {
			ui.Row().Style(style.Gap(10), style.Align(style.Center)).Children(func() {
				runtimeLogo("claude", 20)
				display.Tag(s.tr(review.Verdict.Decision), display.TagProps{
					Color: verdictColor,
					Size:  ltheme.Middle,
					Round: true,
				})
				ui.Spacer()
				if review.SnapshotID != "" {
					ui.Text(s.tr("Snapshot")+" "+review.SnapshotID[:min(12, len(review.SnapshotID))]).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11),
						style.Padding(2, 7), style.Radius(6), style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(
								style.TextColor(p.TextSubtle),
								style.Background(settingsGlassTint(p, 0.50, 0.34)),
								style.BorderColor(settingsGlassCardBorder(p)),
							)
						}),
					).Selectable()
				}
			})
			if review.Stale {
				feedback.Alert(s.tr("This review is stale."), feedback.AlertProps{
					Type:    feedback.Warning,
					Variant: feedback.Soft,
				})
			}
			ui.ScrollView().Style(style.MaxHeight(340), style.Width(style.Fill), style.Padding(0, scrollbarGutter, 0, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
				ui.Column().Style(style.Gap(8), style.Width(style.Fill)).Children(func() {
					if len(review.Verdict.Findings) == 0 {
						display.Empty(display.EmptyProps{
							Icon:  kubai.CircleCheck(),
							Title: s.tr("No findings reported."),
						})
					}
					for i, finding := range review.Verdict.Findings {
						ui.Column().Key(fmt.Sprintf("finding-%d", i)).Style(
							style.Padding(10, 12), style.Gap(4), style.Radius(10), style.BorderWidth(1),
							s.palStyle(func(p palette) style.Attr {
								return style.Of(
									style.Background(settingsGlassTint(p, 0.54, 0.34)),
									style.BorderColor(settingsGlassCardBorder(p)),
								)
							}),
						).Children(func() {
							if finding.File != "" {
								ui.Textf("%s:%d", finding.File, finding.Line).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(12), style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
								).Selectable()
							}
							ui.Text(finding.Issue).Style(
								style.FontSize(13), style.LineHeight(1.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							).Selectable()
						})
					}
				})
			})
			ui.Row().Style(style.Justify(style.End)).Children(func() {
				lobeBtn(s.pal, "close-review", s.trSig("Done"), btnOpts{Variant: action.Primary}).
					OnClick(func() { s.setReviewOpen(false) })
			})
		})
	})
}

func (s *desktop) taskStatus(state domain.TaskState) string {
	if label := taskLabels[state]; label != "" {
		return s.tr(label)
	}
	return string(state)
}
