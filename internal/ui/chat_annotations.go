package ui

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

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

func (s *desktop) composerAnnotationsStrip(c *ui.Context, p palette, t domain.Thread, v *sessionView) {
	if v == nil || len(v.annotations) == 0 {
		return
	}
	lbl := s.annotationCountLabel(len(v.annotations))
	ui.Row(c.Key("composer-ann-strip-"+t.ID)).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
		btn := ui.ButtonBase(c.Key("composer-annotations-"+t.ID)).Label(lbl).
			Height(28).Padding(0, 10).Gap(6).Radius(10).
			AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
		if btn.Hovered() || v.annotationsPopOpen {
			btn.Background(settingsGlassHoverBg(p)).Border(1, p.Accent.Alpha(0.45))
		} else {
			btn.Background(settingsGlassTint(p, 0.72, 0.42)).Border(1, p.Border).
				Shadow(0, 1, 3, 0, p.Shadow.Alpha(0.35))
		}
		icCol := p.TextMuted
		if btn.Hovered() || v.annotationsPopOpen {
			icCol = p.Accent
		}
		btn.Children(func() {
			ui.Icon(c, kubai.MessageSquare()).Size(13, 13).FontSize(13).TextColor(icCol).Shrink(0)
			ui.Text(c, lbl).FontSize(12).FontWeight(560).TextColor(p.Text).SingleLine()
		}).OnClick(func() {
			v.annotationsPopOpen = !v.annotationsPopOpen
		})

		ui.PopoverBase(c.Key("composer-annotations-pop-"+t.ID), btn, &v.annotationsPopOpen, func(panel ui.Element) {
			panel.AttachTo(btn, ui.AnchorTopStart, ui.AnchorBottomStart).Margin(0, 0, 8, 0).AttachedOrigin()
			panel.Width(364).Radius(14).
				Material(liquidPopoverMaterial(p, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).
				Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
				Clip().TextColor(p.Text).Transition(motion.Popup())
			threadID := t.ID
			panel.Children(func() {
				ui.Column(c).FillWidth().Padding(10, 12).Gap(8).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Icon(c, kubai.MessageSquare()).Size(13, 13).FontSize(13).TextColor(ui.Hex("#0A84FF")).Shrink(0)
						ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Quoted comments"), len(v.annotations))).
							FontSize(12.5).FontWeight(620).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
						clrBtn := ui.ButtonBase(c.Key("composer-ann-clear-"+threadID)).Label(s.tr("Clear all")).
							Height(22).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
						if clrBtn.Hovered() {
							clrBtn.Background(settingsGlassHoverBg(p))
						}
						clrBtn.Children(func() {
							ui.Text(c, s.tr("Clear all")).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.clearSelectionAnnotations(threadID)
						})
					})

					ui.Scroll(c.Key("composer-ann-scroll-"+threadID)).FillWidth().MaxHeight(260).Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
						ui.Column(c).FillWidth().Gap(8).Children(func() {
							for i := range v.annotations {
								annID := v.annotations[i].ID
								quoteText := v.annotations[i].Quote
								card := ui.Column(c.Key("composer-ann-card-"+annID)).FillWidth().Padding(8, 10).Gap(6).
									Radius(10).Background(settingsGlassTint(p, 0.56, 0.34)).Border(1, p.BorderSubtle)
								card.Children(func() {
									ui.Row(c).FillWidth().AlignItems(ui.Start).Gap(7).Children(func() {
										ui.Box(c).Size(18, 18).Radius(9, 9, 9, 2).Center().Shrink(0).
											Background(ui.Hex("#0A84FF")).Children(func() {
											ui.Text(c, fmt.Sprintf("%d", i+1)).FontSize(10).FontWeight(700).
												FontFeatures("tnum").TextColor(ui.RGB(255, 255, 255)).SingleLine()
										})
										ui.Box(c).Grow(1).MinWidth(0).Padding(1, 0, 1, 8).
											BorderWidth(0, 0, 0, 2).BorderColor(ui.Hex("#0A84FF").Alpha(0.75)).Children(func() {
											ui.Text(c, quoteText).FontSize(11.5).LineHeight(1.42).
												TextColor(p.TextMuted).MaxLines(2).Ellipsis("…")
										})
										rmBtn := ui.ButtonBase(c.Key("composer-ann-rm-"+annID)).
											Label(fmt.Sprintf("%s #%d", s.tr("Remove"), i+1)).
											Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
										if rmBtn.Hovered() {
											rmBtn.Background(p.DangerSurface)
										}
										rmIconCol := p.TextSubtle
										if rmBtn.Hovered() {
											rmIconCol = p.Danger
										}
										rmBtn.Children(func() {
											ui.Icon(c, kubai.X()).Size(11.5, 11.5).FontSize(11.5).TextColor(rmIconCol)
										}).OnClick(func() {
											s.removeSelectionAnnotation(threadID, annID)
										})
									})
									glassFieldInput(c.Key("ann-note-"+annID), p, &v.annotations[i].Note, field.InputProps{
										Placeholder: s.tr("Add a note (optional)…"),
										Size:        ltheme.Small,
									}).FillWidth()
								})
							}
						})
					})
				})
			})
		})
	})
}

func (s *desktop) renderMessageAnnotationPins(c *ui.Context, p palette, threadID, sourceKey string, host ui.Element) {
	targetID := s.resolveAnnotationThreadID(threadID)
	if targetID == "" || sourceKey == "" {
		return
	}
	v := s.session(targetID)
	if len(v.annotations) == 0 {
		return
	}
	type indexedAnn struct {
		sliceIdx  int
		globalIdx int
	}
	var matches []indexedAnn
	for i := range v.annotations {
		if v.annotations[i].SourceKey == sourceKey {
			matches = append(matches, indexedAnn{sliceIdx: i, globalIdx: i + 1})
		}
	}
	if len(matches) == 0 {
		return
	}

	hb := host.Bounds()
	for _, m := range matches {
		idx := m.sliceIdx
		globalIdx := m.globalIdx
		annID := v.annotations[idx].ID
		pinX := v.annotations[idx].AnchorX
		pinY := v.annotations[idx].AnchorY
		if hb.W > 32 {
			pinX = clampF32(pinX, 6, hb.W-26)
		}
		if hb.H > 28 {
			pinY = clampF32(pinY, 0, hb.H-24)
		}
		wasOpen := v.activeAnnotationPinID == annID
		pinOpen := wasOpen
		pin := ui.ButtonBase(c.Key("ann-pin-"+annID)).
			Label(fmt.Sprintf("%s %d", s.tr("Annotation"), globalIdx)).
			Absolute().Left(pinX).Top(pinY).ZIndex(5).
			Size(22, 22).Radius(11, 11, 11, 3).Center().
			Background(ui.Hex("#0A84FF")).
			Shadow(0, 2, 8, 0, ui.RGBA(10, 132, 255, 0.35)).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		if pin.Hovered() || pinOpen {
			pin.Background(ui.Hex("#0070E0")).Shadow(0, 4, 12, 0, ui.RGBA(10, 132, 255, 0.48))
		}
		pin.Children(func() {
			ui.Text(c, fmt.Sprintf("%d", globalIdx)).FontSize(11).FontWeight(700).
				FontFeatures("tnum").TextColor(ui.RGB(255, 255, 255)).SingleLine()
		}).OnClick(func() {
			if v.activeAnnotationPinID == annID {
				v.activeAnnotationPinID = ""
			} else {
				v.activeAnnotationPinID = annID
			}
		})

		ui.PopoverBase(c.Key("ann-pin-pop-"+annID), pin, &pinOpen, func(panel ui.Element) {
			panel.AttachTo(pin, ui.AnchorTop, ui.AnchorBottom).Margin(0, 0, 6, 0).AttachedOrigin()
			panel.Width(300).Radius(12).
				Material(liquidPopoverMaterial(p, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).
				Shadow(0, 12, 28, 0, liquidGlassShadow(p)).
				Clip().TextColor(p.Text).Transition(motion.Popup())
			panel.Children(func() {
				ui.Column(c).FillWidth().Padding(10, 12).Gap(8).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Box(c).Size(18, 18).Radius(9, 9, 9, 2).Center().Shrink(0).
							Background(ui.Hex("#0A84FF")).Children(func() {
							ui.Text(c, fmt.Sprintf("%d", globalIdx)).FontSize(10).FontWeight(700).
								FontFeatures("tnum").TextColor(ui.RGB(255, 255, 255)).SingleLine()
						})
						ui.Text(c, s.tr("Annotation")).FontSize(12).FontWeight(600).TextColor(p.Text).Grow(1).SingleLine()
						rmBtn := ui.ButtonBase(c.Key("ann-pin-rm-"+annID)).Label(s.tr("Remove")).
							Height(22).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer)
						if rmBtn.Hovered() {
							rmBtn.Background(p.DangerSurface)
						}
						rmCol := p.TextSubtle
						if rmBtn.Hovered() {
							rmCol = p.Danger
						}
						rmBtn.Children(func() {
							ui.Text(c, s.tr("Remove")).FontSize(11).TextColor(rmCol).SingleLine()
						}).OnClick(func() {
							s.removeSelectionAnnotation(targetID, annID)
						})
					})
					ui.Box(c).FillWidth().Padding(2, 0, 2, 8).
						BorderWidth(0, 0, 0, 2).BorderColor(ui.Hex("#0A84FF").Alpha(0.75)).Children(func() {
						ui.Text(c, v.annotations[idx].Quote).FontSize(11.5).LineHeight(1.42).
							TextColor(p.TextMuted).MaxLines(3).Ellipsis("…")
					})
					glassFieldInput(c.Key("ann-pin-note-"+annID), p, &v.annotations[idx].Note, field.InputProps{
						Placeholder: s.tr("Add a note (optional)…"),
						Size:        ltheme.Small,
					}).FillWidth()
				})
			})
		})
		if wasOpen && !pinOpen && v.activeAnnotationPinID == annID {
			v.activeAnnotationPinID = ""
		}
	}
}
