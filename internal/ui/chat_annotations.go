package ui

import (
	"fmt"
	"slices"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

func syncSessionAnnotations(v *sessionView) {
	if v == nil {
		return
	}
	vrx := v.rxInit()
	vrx.annotations.Set(slices.Clone(v.annotations))
	vrx.annotationsPopOpen.Set(v.annotationsPopOpen)
	vrx.activeAnnotationPinID.Set(v.activeAnnotationPinID)
}

func (s *desktop) resolveAnnotationThreadID(threadID string) string {
	if id := strings.TrimSpace(threadID); id != "" {
		return id
	}
	if !s.composingNew && strings.TrimSpace(s.selected) != "" {
		return s.selected
	}
	return ""
}

func (s *desktop) addSelectionAnnotation(threadID, sourceKey, quote string, anchorX, anchorY float32) string {
	targetID := s.resolveAnnotationThreadID(threadID)
	q := strings.TrimSpace(quote)
	if targetID == "" || q == "" {
		return ""
	}
	v := s.session(targetID)
	px := max(float32(0), anchorX)
	py := max(float32(0), anchorY)
	for _, existing := range v.annotations {
		if existing.SourceKey != sourceKey {
			continue
		}
		dx := px - existing.AnchorX
		if dx < 0 {
			dx = -dx
		}
		dy := py - existing.AnchorY
		if dy < 0 {
			dy = -dy
		}
		if dx < 24 && dy < 24 {
			px = existing.AnchorX + 26
		}
	}
	id := "ann-" + domain.ID()[:8]
	v.annotations = append(v.annotations, chatQuoteAnnotation{
		ID:        id,
		SourceKey: sourceKey,
		Quote:     q,
		AnchorX:   px,
		AnchorY:   py,
	})
	v.annotationsGen++
	v.annotationsFocusComposer = true
	v.activeAnnotationPinID = ""
	syncSessionAnnotations(v)
	return id
}

func (s *desktop) removeSelectionAnnotation(threadID, annID string) {
	targetID := s.resolveAnnotationThreadID(threadID)
	if targetID == "" || annID == "" {
		return
	}
	v := s.session(targetID)
	out := v.annotations[:0]
	removed := false
	for _, ann := range v.annotations {
		if ann.ID == annID {
			removed = true
			continue
		}
		out = append(out, ann)
	}
	if !removed {
		return
	}
	v.annotations = out
	v.annotationsGen++
	if v.activeAnnotationPinID == annID {
		v.activeAnnotationPinID = ""
	}
	if len(v.annotations) == 0 {
		v.annotationsPopOpen = false
	}
	syncSessionAnnotations(v)
}

func (s *desktop) clearSelectionAnnotations(threadID string) {
	targetID := s.resolveAnnotationThreadID(threadID)
	if targetID == "" {
		return
	}
	v := s.session(targetID)
	if len(v.annotations) == 0 {
		return
	}
	v.annotations = nil
	v.annotationsGen++
	v.annotationsPopOpen = false
	v.activeAnnotationPinID = ""
	syncSessionAnnotations(v)
}

func blockquoteLines(quote string) string {
	lines := strings.Split(strings.TrimSpace(quote), "\n")
	for i, line := range lines {
		lines[i] = "> " + line
	}
	return strings.Join(lines, "\n")
}

func formatAnnotationsForPrompt(annotations []chatQuoteAnnotation, draftText string) string {
	body := strings.TrimSpace(draftText)
	if len(annotations) == 0 {
		return body
	}
	var b strings.Builder
	if len(annotations) == 1 {
		b.WriteString(blockquoteLines(annotations[0].Quote))
		if note := strings.TrimSpace(annotations[0].Note); note != "" {
			b.WriteByte('\n')
			b.WriteString(note)
		}
	} else {
		for i, ann := range annotations {
			if i > 0 {
				b.WriteString("\n\n")
			}
			fmt.Fprintf(&b, "[%d]\n", i+1)
			b.WriteString(blockquoteLines(ann.Quote))
			if note := strings.TrimSpace(ann.Note); note != "" {
				b.WriteByte('\n')
				b.WriteString(note)
			}
		}
	}
	if body != "" {
		if b.Len() > 0 {
			b.WriteString("\n\n")
		}
		b.WriteString(body)
	}
	return b.String()
}

func (s *desktop) annotationCountLabel(n int) string {
	if n == 1 {
		return s.tr("1 comment")
	}
	return fmt.Sprintf(s.tr("%d comments"), n)
}

func (s *desktop) composerAnnotationsStrip(_ palette, t domain.Thread, v *sessionView) {
	if v == nil {
		return
	}
	vrx := v.rxInit()
	ui.Watch(vrx.annotationsPopOpen.Get, func(open, _ bool) {
		v.annotationsPopOpen = open
	})

	ui.Show(func() bool { return len(vrx.annotations.Get()) > 0 }, func() {
		lblFn := func() string {
			_ = s.rxInit().language.Get()
			return s.annotationCountLabel(len(vrx.annotations.Get()))
		}
		ui.Row().Key("composer-ann-strip-"+t.ID).Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
			btnHov := ui.NewSignal(false)
			btn := ui.ButtonBase().Key("composer-annotations-" + t.ID).Label(lblFn).
				Style(
					style.Height(28),
					style.Padding(0, 10),
					style.Gap(6),
					style.Radius(10),
					style.Align(style.Center),
					style.BorderWidth(1),
					style.Cursor(style.CursorPointer),
					s.palStyle(func(p palette) style.Attr {
						if btnHov.Get() || vrx.annotationsPopOpen.Get() {
							return style.Of(
								p.TransitionAttr,
								style.Background(settingsGlassHoverBg(p)),
								style.BorderColor(p.Accent.Alpha(0.45)),
							)
						}
						return style.Of(
							p.TransitionAttr,
							style.Background(settingsGlassTint(p, 0.72, 0.42)),
							style.BorderColor(p.Border),
							style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 3, Spread: 0, Color: p.Shadow.Alpha(0.35)}),
						)
					}),
				).
				OnHover(btnHov.Set)
			btn.Children(func() {
				ui.Icon(kubai.MessageSquare()).Style(
					style.Width(13),
					style.Height(13),
					style.FontSize(13),
					style.TextColor(func() style.Color {
						p := s.pal()
						if btnHov.Get() || vrx.annotationsPopOpen.Get() {
							return p.Accent
						}
						return p.TextMuted
					}),
					style.NoShrink(true),
				)
				ui.Text(lblFn).Style(
					style.FontSize(12),
					style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					style.SingleLine(true),
				)
			}).OnClick(func() {
				next := !vrx.annotationsPopOpen.Peek()
				v.annotationsPopOpen = next
				vrx.annotationsPopOpen.Set(next)
			})

			ui.PopoverBase(btn, vrx.annotationsPopOpen, func(panel ui.Element) {
				threadID := t.ID
				panel.Key("composer-annotations-pop-"+threadID).Style(
					style.Width(364),
					style.Radius(14),
					style.BorderWidth(1),
					style.Overflow(style.Clip),
					motion.Popup(),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.BorderColor(liquidGlassBorder(p)),
							style.Shadow(style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: liquidGlassShadow(p)}),
							style.TextColor(p.Text),
						)
					}),
				).MaterialFunc(func() ui.Material {
					return liquidPopoverMaterial(s.pal(), s.themeWaveActive())
				})
				panel.Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Padding(10, 12), style.Gap(8)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
							ui.Icon(kubai.MessageSquare()).Style(
								style.Width(13),
								style.Height(13),
								style.FontSize(13),
								style.TextColor(style.Hex("#0A84FF")),
								style.NoShrink(true),
							)
							ui.Text(func() string {
								_ = s.rxInit().language.Get()
								return fmt.Sprintf("%s (%d)", s.tr("Quoted comments"), len(vrx.annotations.Get()))
							}).Style(
								style.FontSize(12.5),
								style.FontWeight(620),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.Grow(1),
								style.MinWidth(0),
								style.SingleLine(true),
							)
							clrBtn := ui.ButtonBase().Key("composer-ann-clear-" + threadID).Label(s.trSig("Clear all")).
								Style(
									style.Height(22),
									style.Padding(0, 8),
									style.Radius(6),
									style.Align(style.Center),
									style.Justify(style.Center),
									style.Cursor(style.CursorPointer),
									s.palStyle(func(p palette) style.Attr {
										return style.Of(p.TransitionAttr, style.Hover(style.Background(settingsGlassHoverBg(p))))
									}),
								)
							clrBtn.Children(func() {
								ui.Text(s.trSig("Clear all")).Style(
									style.FontSize(11),
									style.FontWeight(540),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.SingleLine(true),
								)
							}).OnClick(func() {
								s.clearSelectionAnnotations(threadID)
							})
						})

						ui.ScrollView().Key("composer-ann-scroll-"+threadID).Style(style.Width(style.Fill), style.MaxHeight(260), style.Padding(0, scrollbarCompactGutter, 0, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
							ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
								ui.Dynamic(func() {
									anns := vrx.annotations.Get()
									for i := range anns {
										idx := i
										annID := anns[idx].ID
										quoteText := anns[idx].Quote
										noteSig := ui.NewSignal(anns[idx].Note)
										card := ui.Column().Key("composer-ann-card-"+annID).Style(
											style.Width(style.Fill),
											style.Padding(8, 10),
											style.Gap(6),
											style.Radius(10),
											style.BorderWidth(1),
											s.palStyle(func(p palette) style.Attr {
												return style.Of(
													style.Background(settingsGlassTint(p, 0.56, 0.34)),
													style.BorderColor(p.BorderSubtle),
												)
											}),
										)
										card.Children(func() {
											ui.Row().Style(style.Width(style.Fill), style.Align(style.Start), style.Gap(7)).Children(func() {
												ui.Box().Style(
													style.Width(18),
													style.Height(18),
													style.Align(style.Center),
													style.Justify(style.Center),
													style.NoShrink(true),
													style.Background(style.Hex("#0A84FF")),
													style.Radius(9, 9, 9, 2),
												).Children(func() {
													ui.Textf("%d", idx+1).Style(style.FontSize(10), style.FontWeight(700), style.FontFeatures("tnum"), style.TextColor(style.RGB(255, 255, 255)), style.SingleLine(true))
												})
												ui.Box().Style(
													style.Grow(1),
													style.MinWidth(0),
													style.Padding(1, 0, 1, 8),
													style.BorderColor(style.Hex("#0A84FF").Alpha(0.75)),
													style.BorderWidth(0, 0, 0, 2),
												).Children(func() {
													ui.Text(quoteText).Style(
														style.FontSize(11.5),
														style.LineHeight(1.42),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
														style.MaxLines(2),
														style.Ellipsis("…"),
													)
												})
												rmHov := ui.NewSignal(false)
												rmBtn := ui.ButtonBase().Key("composer-ann-rm-"+annID).
													Label(fmt.Sprintf("%s #%d", s.tr("Remove"), idx+1)).
													Style(
														style.Width(20),
														style.Height(20),
														style.Radius(6),
														style.Align(style.Center),
														style.Justify(style.Center),
														style.NoShrink(true),
														style.Cursor(style.CursorPointer),
														s.palStyle(func(p palette) style.Attr {
															return style.Hover(style.Background(p.DangerSurface))
														}),
													).
													OnHover(rmHov.Set)
												rmBtn.Children(func() {
													ui.Icon(kubai.X()).Style(
														style.Width(11.5),
														style.Height(11.5),
														style.FontSize(11.5),
														style.TextColor(func() style.Color {
															p := s.pal()
															if rmHov.Get() {
																return p.Danger
															}
															return p.TextSubtle
														}),
													)
												}).OnClick(func() {
													s.removeSelectionAnnotation(threadID, annID)
												})
											})
											inp := glassFieldInput(s.pal, noteSig, field.InputProps{
												Placeholder: s.tr("Add a note (optional)…"),
												Size:        ltheme.Small,
											})
											inp.Key("composer-ann-note-" + annID).OnChange(func() {
												val := noteSig.Peek()
												for j := range v.annotations {
													if v.annotations[j].ID == annID {
														v.annotations[j].Note = val
														break
													}
												}
											}).Style(style.Width(style.Fill))
										})
									}
								})
							})
						})
					})
				})
			}, ui.Placement{Side: ui.SideTop, Align: style.Start, Offset: 8})
		})
	})
}

func (s *desktop) renderMessageAnnotationPins(_ palette, threadID, sourceKey string, host ui.Element) {
	targetID := s.resolveAnnotationThreadID(threadID)
	if targetID == "" || sourceKey == "" {
		return
	}
	v := s.session(targetID)
	vrx := v.rxInit()

	ui.Dynamic(func() {
		anns := vrx.annotations.Get()
		if len(anns) == 0 {
			return
		}
		type indexedAnn struct {
			ann       chatQuoteAnnotation
			globalIdx int
		}
		var matches []indexedAnn
		for i, a := range anns {
			if a.SourceKey == sourceKey {
				matches = append(matches, indexedAnn{ann: a, globalIdx: i + 1})
			}
		}
		if len(matches) == 0 {
			return
		}

		for _, m := range matches {
			ann := m.ann
			globalIdx := m.globalIdx
			annID := ann.ID
			pinOpenSig := ui.NewSignal(vrx.activeAnnotationPinID.Peek() == annID)
			ui.Watch(vrx.activeAnnotationPinID.Get, func(activeID, _ string) {
				want := activeID == annID
				if pinOpenSig.Peek() != want {
					pinOpenSig.Set(want)
				}
			})
			ui.Watch(pinOpenSig.Get, func(open, prev bool) {
				if prev && !open && v.activeAnnotationPinID == annID {
					v.activeAnnotationPinID = ""
					vrx.activeAnnotationPinID.Set("")
				}
			})

			pinHov := ui.NewSignal(false)
			pin := ui.ButtonBase().Key("ann-pin-"+annID).
				Label(fmt.Sprintf("%s %d", s.tr("Annotation"), globalIdx)).
				Style(
					style.Position(style.Absolute),
					style.Width(22),
					style.Height(22),
					style.ZIndex(5),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.Cursor(style.CursorPointer),
					style.Radius(11, 11, 11, 3),
					style.Dynamic(func() style.Attr {
						sz := host.Size().Get()
						pinX := ann.AnchorX
						pinY := ann.AnchorY
						if sz.Width > 32 {
							pinX = clampF32(pinX, 6, sz.Width-26)
						}
						if sz.Height > 28 {
							pinY = clampF32(pinY, 0, sz.Height-24)
						}
						p := s.pal()
						bg := style.Hex("#0A84FF")
						sh := style.BoxShadow{X: 0, Y: 2, Blur: 8, Spread: 0, Color: style.RGBA(10, 132, 255, 0.35)}
						if pinHov.Get() || pinOpenSig.Get() {
							bg = style.Hex("#0070E0")
							sh = style.BoxShadow{X: 0, Y: 4, Blur: 12, Spread: 0, Color: style.RGBA(10, 132, 255, 0.48)}
						}
						return style.Of(p.TransitionAttr, style.Left(pinX), style.Top(pinY), style.Background(bg), style.Shadow(sh))
					}),
				).
				OnHover(pinHov.Set)
			pin.Children(func() {
				ui.Textf("%d", globalIdx).Style(style.FontSize(11), style.FontWeight(700), style.FontFeatures("tnum"), style.TextColor(style.RGB(255, 255, 255)), style.SingleLine(true))
			}).OnClick(func() {
				if v.activeAnnotationPinID == annID {
					v.activeAnnotationPinID = ""
					vrx.activeAnnotationPinID.Set("")
				} else {
					v.activeAnnotationPinID = annID
					vrx.activeAnnotationPinID.Set(annID)
				}
			})

			ui.PopoverBase(pin, pinOpenSig, func(panel ui.Element) {
				noteSig := ui.NewSignal(ann.Note)
				panel.Key("ann-pin-pop-"+annID).Style(
					style.Width(300),
					style.Radius(12),
					style.BorderWidth(1),
					style.Overflow(style.Clip),
					motion.Popup(),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.BorderColor(liquidGlassBorder(p)),
							style.Shadow(style.BoxShadow{X: 0, Y: 12, Blur: 28, Spread: 0, Color: liquidGlassShadow(p)}),
							style.TextColor(p.Text),
						)
					}),
				).MaterialFunc(func() ui.Material {
					return liquidPopoverMaterial(s.pal(), s.themeWaveActive())
				})
				panel.Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Padding(10, 12), style.Gap(8)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
							ui.Box().Style(
								style.Width(18),
								style.Height(18),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.NoShrink(true),
								style.Background(style.Hex("#0A84FF")),
								style.Radius(9, 9, 9, 2),
							).Children(func() {
								ui.Textf("%d", globalIdx).Style(style.FontSize(10), style.FontWeight(700), style.FontFeatures("tnum"), style.TextColor(style.RGB(255, 255, 255)), style.SingleLine(true))
							})
							ui.Text(s.trSig("Annotation")).Style(
								style.FontSize(12),
								style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.Grow(1),
								style.SingleLine(true),
							)
							rmHov := ui.NewSignal(false)
							rmBtn := ui.ButtonBase().Key("ann-pin-rm-" + annID).Label(s.trSig("Remove")).
								Style(
									style.Height(22),
									style.Padding(0, 7),
									style.Radius(6),
									style.Align(style.Center),
									style.Justify(style.Center),
									style.Cursor(style.CursorPointer),
									s.palStyle(func(p palette) style.Attr {
										return style.Hover(style.Background(p.DangerSurface))
									}),
								).
								OnHover(rmHov.Set)
							rmBtn.Children(func() {
								ui.Text(s.trSig("Remove")).Style(
									style.FontSize(11),
									style.TextColor(func() style.Color {
										p := s.pal()
										if rmHov.Get() {
											return p.Danger
										}
										return p.TextSubtle
									}),
									style.SingleLine(true),
								)
							}).OnClick(func() {
								s.removeSelectionAnnotation(targetID, annID)
							})
						})
						ui.Box().Style(
							style.Width(style.Fill),
							style.Padding(2, 0, 2, 8),
							style.BorderColor(style.Hex("#0A84FF").Alpha(0.75)),
							style.BorderWidth(0, 0, 0, 2),
						).Children(func() {
							ui.Text(ann.Quote).Style(
								style.FontSize(11.5),
								style.LineHeight(1.42),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.MaxLines(3),
								style.Ellipsis("…"),
							)
						})
						inp := glassFieldInput(s.pal, noteSig, field.InputProps{
							Placeholder: s.tr("Add a note (optional)…"),
							Size:        ltheme.Small,
						})
						inp.Key("ann-pin-note-" + annID).OnChange(func() {
							val := noteSig.Peek()
							for j := range v.annotations {
								if v.annotations[j].ID == annID {
									v.annotations[j].Note = val
									break
								}
							}
						}).Style(style.Width(style.Fill))
					})
				})
			}, ui.Placement{Side: ui.SideTop, Align: style.Center, Offset: 6})
		}
	})
}
