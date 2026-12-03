package ui

import (
	"fmt"
	"sort"
	"strings"

	"kephal/internal/app"
	"kephal/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/choice"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"kephal/internal/ui/kubai"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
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

func (s *desktop) tasks(c *ui.Context, p palette, thread domain.Thread) {
	targets, _ := s.targets(thread)
	ui.Row(c).Padding(8, 12).Gap(8).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Text(c, fmt.Sprintf("%s · %d", s.tr("Handoffs"), len(s.snapshot.Tasks))).
			FontSize(12).FontWeight(560).TextColor(p.TextMuted).Grow(1)
		if p.Nebula {
			nebulaGradientButton(c, p, "open-handoff", s.tr("Delegate task"), kubai.GitPullRequest(), 26, len(targets) == 0 || thread.TaskID != "" || !s.connected, func() {
				s.handoff = handoffView{open: true, source: thread.ID, target: targets[0]}
			})
		} else {
			lobeBtn(c, p, "open-handoff", s.tr("Delegate task"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     kubai.GitPullRequest(),
				Disabled: len(targets) == 0 || thread.TaskID != "" || !s.connected,
			}).OnClick(func() {
				s.handoff = handoffView{open: true, source: thread.ID, target: targets[0]}
			})
		}
	})

	ui.Scroll(c).Grow(1).MinHeight(0).Padding(10, 12).Children(func() {
		ui.Column(c).FillWidth().Gap(10).Children(func() {
			if len(s.snapshot.Tasks) == 0 {
				desc := s.tr("No handoffs yet.")
				if len(targets) == 0 {
					desc = s.tr("Create a session in another project to hand off work.")
				}
				if p.Nebula {
					nebulaEmptyState(c, p, kubai.GitPullRequest(), s.tr("Handoffs"), desc, "", nil)
				} else {
					display.Empty(c, display.EmptyProps{
						Icon:        kubai.GitPullRequest(),
						Title:       s.tr("Handoffs"),
						Description: desc,
					})
				}
				return
			}
			for _, item := range s.snapshot.Tasks {
				task := item
				worker, hasWorker := s.thread(task.WorkerThreadID)
				source, hasSource := s.thread(task.SourceThreadID)
				tileBg, tileBorder, tileFg := p.AccentSurface, p.Accent.Alpha(0.24), p.Accent
				switch task.State {
				case domain.TaskAccepted, domain.TaskReady:
					tileBg, tileBorder, tileFg = p.SuccessSurface, p.Success.Alpha(0.24), p.Success
				case domain.TaskBlocked, domain.TaskReconcile:
					tileBg, tileBorder, tileFg = p.WarningSurface, p.Warning.Alpha(0.24), p.Warning
				case domain.TaskCancelled:
					tileBg, tileBorder, tileFg = p.SurfaceHover, p.BorderSubtle, p.TextMuted
				}
				cardBg := p.SurfaceRaised
				cardBorder := p.BorderSubtle
				cardRad := float32(10)
				if p.Nebula {
					cardBg = p.Surface
					cardBorder = p.Border
					cardRad = 12
					if task.State == domain.TaskReady {
						cardBorder = p.Success.Alpha(0.38)
					} else if task.State == domain.TaskImplementing || task.State == domain.TaskVerifying || task.State == domain.TaskReviewing {
						cardBorder = p.Accent.Alpha(0.36)
					}
				}
				ui.Column(c.Key(task.ID)).Padding(11, 13).Radius(cardRad).Gap(8).
					Background(cardBg).Border(1, cardBorder).Children(func() {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						ui.Box(c).Size(24, 24).Radius(7).Center().Shrink(0).
							Background(tileBg).Border(1, tileBorder).Children(func() {
							ui.Icon(c, kubai.Bot()).FontSize(12.5).TextColor(tileFg)
						})
						ui.Text(c, task.Title).FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						if p.Nebula {
							nebulaStatusPill(c, s.taskStatus(task.State), tileFg)
						} else {
							display.Tag(c, s.taskStatus(task.State), display.TagProps{
								Color: taskTagColor(task.State),
								Size:  ltheme.Small,
								Round: true,
							})
						}
					})

					// Source -> Target project handoff strip (Spec 5.8, 29-collaboration-tasks)
					if p.Nebula && (hasSource || hasWorker) {
						srcProj := s.projectFor(source.ProjectID)
						dstProj := s.projectFor(worker.ProjectID)
						if srcProj.Name != "" || dstProj.Name != "" {
							ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
								if srcProj.Name != "" {
									projectBadge(c, srcProj, p.Dark, 16)
									ui.Text(c, srcProj.Name).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
								}
								ui.Icon(c, kubai.ArrowRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
								if dstProj.Name != "" {
									projectBadge(c, dstProj, p.Dark, 16)
									ui.Text(c, dstProj.Name).FontSize(11).FontWeight(540).TextColor(p.Text).SingleLine()
								}
							})
						}
					}

					// 5-stage Nebula pipeline indicator (Spec 5.8: 已排队 → 实现中 → 验证中 → 审查中 → 待接收)
					if p.Nebula {
						s.taskPipelineStrip(c, p, task.State)
					}

					if hasWorker || task.ReviewerThreadID != "" {
						ui.Row(c).Wrap().Gap(6).AlignItems(ui.Center).Children(func() {
							if hasWorker && worker.Runtime != "" {
								ui.Row(c).Height(20).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).
									Background(p.SurfaceHover).Border(1, p.BorderSubtle).Children(func() {
									runtimeLogo(c, worker.Runtime, 11)
									ui.Text(c, runtimeName(worker.Runtime)).FontSize(10.5).FontWeight(500).TextColor(p.TextMuted).SingleLine()
								})
							}
							if task.ReviewerThreadID != "" {
								ui.Row(c).Height(20).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).
									Background(p.SurfaceHover).Border(1, p.BorderSubtle).Children(func() {
									runtimeLogo(c, "claude", 11)
									ui.Text(c, fmt.Sprintf("Claude · %s %d", s.tr("Attempt"), task.Attempt)).
										FontSize(10.5).TextColor(p.TextMuted).SingleLine()
								})
							}
						})
					}

					if task.Detail != "" {
						ui.Text(c, task.Detail).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted).Selectable()
					}

					if task.ContractDigest != "" || task.EvidenceID != "" {
						ui.Row(c).Wrap().Gap(6).Children(func() {
							if task.ContractDigest != "" {
								ui.Text(c, s.tr("Contract revision 1")+" · "+task.ContractDigest[:min(8, len(task.ContractDigest))]).
									Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).Padding(2, 6).Radius(5).Background(p.Surface)
							}
							if task.EvidenceID != "" {
								ui.Text(c, s.tr("Evidence")+" "+task.EvidenceID[:min(12, len(task.EvidenceID))]).
									Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).Padding(2, 6).Radius(5).Background(p.Surface).Selectable()
							}
						})
					}

					ui.Row(c).Wrap().Gap(6).Children(func() {
						if task.State == domain.TaskReady {
							if p.Nebula {
								nebulaGradientButton(c, p, "accept-"+task.ID, s.tr("Accept handoff"), kubai.Check(), 26, false, func() {
									s.call("task.accept", app.TaskParams{ID: task.ID}, nil, nil)
								})
							} else {
								lobeBtn(c, p, "accept-"+task.ID, s.tr("Accept handoff"), btnOpts{
									Variant: action.Primary,
									Size:    ltheme.Small,
									Icon:    kubai.Check(),
								}).OnClick(func() {
									s.call("task.accept", app.TaskParams{ID: task.ID}, nil, nil)
								})
							}
						}
						if hasWorker && worker.ID != thread.ID {
							if p.Nebula {
								nebulaSecondaryButton(c, p, "worker-"+task.ID, s.tr("Open worker"), nil, 26, false, func() {
									s.selectThread(worker)
								})
							} else {
								lobeBtn(c, p, "worker-"+task.ID, s.tr("Open worker"), btnOpts{
									Variant: action.Default,
									Size:    ltheme.Small,
								}).OnClick(func() { s.selectThread(worker) })
							}
						}
						if task.ReviewID != "" {
							if p.Nebula {
								nebulaSecondaryButton(c, p, "review-"+task.ID, s.tr("View review"), nil, 26, false, func() {
									s.openReview(task.ReviewID)
								})
							} else {
								lobeBtn(c, p, "review-"+task.ID, s.tr("View review"), btnOpts{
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
}

func (s *desktop) taskPipelineStrip(c *ui.Context, p palette, state domain.TaskState) {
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
	ui.Row(c).FillWidth().Gap(3).AlignItems(ui.Center).Children(func() {
		for _, st := range stages {
			done := allDone || (activeStep >= 0 && st.step < activeStep)
			cur := !allDone && activeStep == st.step
			barCol := p.BorderSubtle
			lblCol := p.TextSubtle
			if done {
				barCol = p.Success
				lblCol = p.TextMuted
			} else if cur {
				barCol = p.Accent
				lblCol = p.Accent
			}
			ui.Column(c).Grow(1).Basis(0).MinWidth(0).Gap(3).Children(func() {
				bar := ui.Box(c).FillWidth().Height(3).Radius(1.5)
				if cur {
					bar.Draw(func(pt *ui.Painter, r ui.Rect) {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 90,
							Stops: []ui.GradientStop{
								{Color: p.SendGrad[0], At: 0},
								{Color: p.SendGrad[1], At: 1},
							},
						}, 1.5)
					})
				} else {
					bar.Background(barCol)
				}
				ui.Text(c, st.label).FontSize(9.5).FontWeight(480).TextColor(lblCol).SingleLine().Ellipsis("…")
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

func (s *desktop) handoffDialog(c *ui.Context, p palette) {
	h := &s.handoff
	liquidModalDialog(c, "handoff-modal", &h.open, s.tr("Delegate task"), 520, p, s.themeWave.active, s.tr("Close"), func() {
		source, _ := s.thread(h.source)
		choices, ids := s.targets(source)
		selected, _ := s.thread(ids[h.target])
		useReview := selected.ID == source.ID || h.review
		canReview := selected.Runtime == "codex" && s.probes["claude"].Available

		opts := make([]field.SelectOption, 0, len(choices))
		for _, ch := range choices {
			icon := kubai.GitBranch()
			if th, ok := s.thread(ids[ch]); ok {
				icon = aiBrandSVG(th.Runtime, false)
			}
			opts = append(opts, field.SelectOption{Value: ch, Label: ch, Icon: icon})
		}

		ui.Column(c).Gap(12).Children(func() {
			ui.Column(c).Gap(5).Children(func() {
				fieldLabel(c, p, s.tr("Target session"))
				field.Select(c.Key("handoff-target"), &h.target, field.SelectProps{
					Options:     opts,
					Placeholder: s.tr("Target session"),
				}).Label(s.tr("Target session"))
			})
			ui.Column(c).Gap(5).Children(func() {
				fieldLabel(c, p, s.tr("Task title"))
				glassFieldInput(c.Key("handoff-title"), p, &h.title, field.InputProps{
					Placeholder: s.tr("Task title"),
				}).Label(s.tr("Task title"))
			})
			ui.Column(c).Gap(5).Children(func() {
				fieldLabel(c, p, s.tr("Requirements and acceptance criteria"))
				glassFieldTextArea(c.Key("handoff-request"), p, &h.request, field.TextAreaProps{
					Placeholder: s.tr("Requirements and acceptance criteria"),
					MinRows:     3,
					MaxRows:     6,
				}).Label(s.tr("Requirements and acceptance criteria"))
			})
			ui.Column(c).Gap(5).Children(func() {
				fieldLabel(c, p, s.tr("Contract (optional)"))
				glassFieldTextArea(c.Key("handoff-contract"), p, &h.contract, field.TextAreaProps{
					Placeholder: s.tr("Contract (optional)"),
					MinRows:     2,
					MaxRows:     5,
				}).Label(s.tr("Contract (optional)"))
			})
			ui.Column(c).Gap(5).Children(func() {
				fieldLabel(c, p, s.tr("Verification command"))
				glassFieldInput(c.Key("handoff-check"), p, &h.check, field.InputProps{
					Placeholder: "go test ./...",
					Prefix:      kubai.Terminal(),
				}).Label(s.tr("Verification command")).Font(p.CodeFont)
			})

			if canReview {
				if selected.ID != source.ID {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						choice.Checkbox(c.Key("handoff-review"), &h.review, s.tr("Require Claude review"), choice.CheckboxProps{})
						runtimeLogo(c, "claude", 14)
					})
				}
				if useReview {
					ui.Column(c).Gap(5).Children(func() {
						fieldLabel(c, p, s.tr("Claude model (optional)"))
						glassFieldInput(c.Key("reviewer-model"), p, &h.reviewerModel, field.InputProps{
							Placeholder: s.tr("Claude model (optional)"),
						}).Label(s.tr("Claude model (optional)"))
					})
				}
			}

			choice.Checkbox(c.Key("handoff-wake"), &h.wake, s.tr("Continue source session after verification"), choice.CheckboxProps{})

			ui.Row(c).Gap(8).Justify(ui.End).Padding(4, 0, 0, 0).Children(func() {
				if p.Nebula {
					nebulaSecondaryButton(c, p, "handoff-cancel", s.tr("Cancel"), nil, 30, false, func() { h.open = false })
					nebulaGradientButton(c, p, "handoff-send", s.tr("Delegate task"), kubai.GitPullRequest(), 30,
						ids[h.target] == "" || strings.TrimSpace(h.title) == "" || strings.TrimSpace(h.request) == "" || strings.TrimSpace(h.check) == "",
						func() {
							req := app.DelegateParams{
								SourceThreadID: h.source, TargetThreadID: ids[h.target], Title: h.title,
								Request: h.request, Contract: h.contract, Check: h.check, WakeSource: h.wake,
								Review: canReview && useReview, ReviewerModel: h.reviewerModel,
							}
							h.open = false
							s.call("task.delegate", req, nil, func(err error) {
								if err != nil {
									h.open = true
								}
							})
						})
				} else {
					lobeBtn(c, p, "handoff-cancel", s.tr("Cancel"), btnOpts{Variant: action.Default}).
						OnClick(func() { h.open = false })
					lobeBtn(c, p, "handoff-send", s.tr("Delegate task"), btnOpts{
						Variant:  action.Primary,
						Icon:     kubai.GitPullRequest(),
						Disabled: ids[h.target] == "" || strings.TrimSpace(h.title) == "" || strings.TrimSpace(h.request) == "" || strings.TrimSpace(h.check) == "",
					}).OnClick(func() {
						req := app.DelegateParams{
							SourceThreadID: h.source, TargetThreadID: ids[h.target], Title: h.title,
							Request: h.request, Contract: h.contract, Check: h.check, WakeSource: h.wake,
							Review: canReview && useReview, ReviewerModel: h.reviewerModel,
						}
						h.open = false
						s.call("task.delegate", req, nil, func(err error) {
							if err != nil {
								h.open = true
							}
						})
					})
				}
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
			s.review, s.reviewOpen = review, true
		})
	}()
}

func (s *desktop) reviewDialog(c *ui.Context, p palette) {
	liquidModalDialog(c, "review-modal", &s.reviewOpen, s.tr("Claude review"), 540, p, s.themeWave.active, s.tr("Close"), func() {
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
		ui.Column(c).Gap(12).Children(func() {
			ui.Row(c).Gap(10).AlignItems(ui.Center).Children(func() {
				runtimeLogo(c, "claude", 20)
				display.Tag(c, s.tr(review.Verdict.Decision), display.TagProps{
					Color: verdictColor,
					Size:  ltheme.Middle,
					Round: true,
				})
				ui.Spacer(c)
				if review.SnapshotID != "" {
					ui.Text(c, s.tr("Snapshot")+" "+review.SnapshotID[:min(12, len(review.SnapshotID))]).
						Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).Padding(2, 7).Radius(6).
						Background(settingsGlassTint(p, 0.50, 0.34)).Border(1, settingsGlassCardBorder(p)).Selectable()
				}
			})
			if review.Stale {
				feedback.Alert(c, s.tr("This review is stale."), feedback.AlertProps{
					Type:    feedback.Warning,
					Variant: feedback.Soft,
				})
			}
			ui.Scroll(c).MaxHeight(340).FillWidth().Padding(0, scrollbarGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
				ui.Column(c).Gap(8).FillWidth().Children(func() {
					if len(review.Verdict.Findings) == 0 {
						display.Empty(c, display.EmptyProps{
							Icon:  kubai.CircleCheck(),
							Title: s.tr("No findings reported."),
						})
					}
					for i, finding := range review.Verdict.Findings {
						ui.Column(c.Key(fmt.Sprintf("finding-%d", i))).Padding(10, 12).Gap(4).Radius(10).
							Background(settingsGlassTint(p, 0.54, 0.34)).Border(1, settingsGlassCardBorder(p)).Children(func() {
							if finding.File != "" {
								ui.Text(c, fmt.Sprintf("%s:%d", finding.File, finding.Line)).
									Font(p.CodeFont).FontSize(12).FontWeight(600).TextColor(p.Accent).Selectable()
							}
							ui.Text(c, finding.Issue).FontSize(13).LineHeight(1.5).TextColor(p.Text).Selectable()
						})
					}
				})
			})
			ui.Row(c).Justify(ui.End).Children(func() {
				lobeBtn(c, p, "close-review", s.tr("Done"), btnOpts{Variant: action.Primary}).
					OnClick(func() { s.reviewOpen = false })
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
