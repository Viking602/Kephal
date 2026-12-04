package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

type messageLaunch struct {
	runID           string
	steerText       string
	acceptedAt      time.Time
	startedAt       time.Time
	lift            float32
	hasMedia        bool
	expectImmediate bool
	isSteer         bool
	previewText     string
	attCount        int
	skillCount      int
	originRect      ui.Rect
	targetRect      ui.Rect
	hasOrigin       bool
	hasTarget       bool
	liveProg        float32
	reduceMotion    bool
}

type messageLaunchOpts struct {
	runID           string
	steerText       string
	hasMedia        bool
	expectImmediate bool
	isSteer         bool
	previewText     string
	attCount        int
	skillCount      int
	originRect      ui.Rect
}

type queuePromoteAnim struct {
	startedAt    time.Time
	fromQueue    bool
	reduceMotion bool
}

type composerDraftEditor struct {
	buffer ui.TextBuffer
	text   string
}

// The indexed editor measures just enough paragraphs for the visible lines.
// Keep the string binding for draft persistence, sends, and menu edits.
func (e *composerDraftEditor) textArea(c *ui.Context, p palette, draft *string, onChange func()) ui.Element {
	if *draft != e.text {
		e.text = *draft
		e.buffer.Set(e.text)
	}
	return glassEditMenu(ui.TextAreaBufferBase(c, &e.buffer), p).OnChange(func() {
		text := e.buffer.String()
		if text == e.text {
			return
		}
		e.text, *draft = text, text
		if onChange != nil {
			onChange()
		}
	})
}

func (e *composerDraftEditor) keyHandler(draft *string, handle func(ui.TextKey) bool) func(ui.TextKey) bool {
	return func(key ui.TextKey) bool {
		switch key.Key {
		case ui.KeyEscape, ui.KeyDown, ui.KeyUp, ui.KeyTab, ui.KeyEnter:
		default:
			return false
		}
		// Text and the shortcut can arrive in the same frame. Read the live value
		// before handling the shortcut, then apply any replacement immediately.
		text := key.Text()
		*draft = text
		if !handle(key) {
			return false
		}
		if *draft != text {
			e.text = *draft
			key.SetText(e.text)
		}
		return true
	}
}

func (s *desktop) handleComposerCompletionKey(key ui.TextKey, mention agentMentionTarget, slash slashMenuTarget) bool {
	if key.Key == ui.KeyEnter && key.Mods != 0 {
		return false
	}
	return s.handleComposerAgentMentionKey(key, mention) || s.handleComposerSlashKey(key, slash)
}

const (
	messageFadeDuration   = 110 * time.Millisecond
	messageLaunchDuration = 360 * time.Millisecond
	mediaFadeDuration     = 140 * time.Millisecond
	mediaLaunchDuration   = 360 * time.Millisecond
	queuePromoteDuration  = 360 * time.Millisecond
)

// Smooth monotonic ease curves: fast launch out of the composer input box and
// critically-damped zero-overshoot deceleration straight into the message's slot.
var (
	messageLaunchEase = ui.CubicBezier(0.22, 1.0, 0.36, 1.0)
	mediaLaunchEase   = ui.CubicBezier(0.20, 0.96, 0.28, 1.0)
	messageScaleEase  = ui.CubicBezier(0.16, 1.0, 0.30, 1.0)
	queuePromoteEase  = ui.CubicBezier(0.16, 1.0, 0.30, 1.0)
)

func (v *sessionView) markMessageSent(runID string) {
	v.markMessageSentWithOptions(runID, false, false)
}

func (v *sessionView) markMessageSentWithOptions(runID string, hasMedia, expectImmediate bool) {
	v.markMessageSentWithTrajectory(messageLaunchOpts{
		runID:           runID,
		hasMedia:        hasMedia,
		expectImmediate: expectImmediate,
		originRect:      v.composerInputRect,
	})
}

func (v *sessionView) markMessageSentWithTrajectory(opts messageLaunchOpts) {
	preview := strings.TrimSpace(opts.previewText)
	if preview != "" {
		preview = strings.Join(strings.Fields(preview), " ")
		if runes := []rune(preview); len(runes) > 96 {
			preview = string(runes[:95]) + "…"
		}
	}
	v.sentMessage = messageLaunch{
		runID:           opts.runID,
		steerText:       strings.TrimSpace(opts.steerText),
		acceptedAt:      time.Now(),
		hasMedia:        opts.hasMedia,
		expectImmediate: opts.expectImmediate,
		isSteer:         opts.isSteer,
		previewText:     preview,
		attCount:        opts.attCount,
		skillCount:      opts.skillCount,
		originRect:      opts.originRect,
		hasOrigin:       opts.originRect.W > 4 && opts.originRect.H > 4,
	}
	if len(v.history) == 0 {
		v.historySeeded = true
	}
}

func (v *sessionView) sentMessageIsLatest(queued []domain.Run) bool {
	runID := v.sentMessage.runID
	if runID == "" {
		return false
	}
	if len(queued) > 0 {
		return queued[len(queued)-1].ID == runID
	}
	for _, entry := range slices.Backward(v.history) {
		switch entry.Kind {
		case "usage", "diagnostic":
			continue
		case "assistant":
			if strings.TrimSpace(entry.Text) == "" {
				continue
			}
			return false
		case "result":
			if entry.Status == string(domain.Completed) && strings.TrimSpace(entry.Text) == "" {
				continue
			}
			return false
		case "input":
			return entry.RunID == runID
		default:
			if isHookEntry(entry) && !isHookFailed(entry) {
				continue
			}
			// Once the agent has emitted visible work/reasoning/reply entries after the
			// sent prompt, the user's bubble is no longer the latest item at the bottom
			// and must not keep the extra launch lift below the finished reply.
			return false
		}
	}
	return false
}

// animateSentMessage drives a silky native-VSync (120Hz) curved trajectory launch from the
// composer input box directly to the destination message bubble, settling strictly to 0 FPS.
// Returns (active, progress) so callers can coordinate handoff opacity & landing rim sheen.
func (v *sessionView) animateSentMessage(c *ui.Context, bubble ui.Element, runID string) (bool, float32) {
	launch := &v.sentMessage
	match := !launch.isSteer && runID != "" && runID == launch.runID && !launch.acceptedAt.IsZero()
	return v.animateSentBubble(c, bubble, match)
}

// animateSentSteer drives the composer-to-message trajectory launch for a mid-turn steer bubble.
func validSteerDraft(runtime string, v *sessionView) bool {
	text := strings.TrimSpace(formatAnnotationsForPrompt(v.annotations, v.draft))
	structured := len(v.attachments)+len(v.skills)+len(v.delegations) > 0
	return (text != "" || structured) && (runtime == "codex" || !structured) && len(text) <= app.MaxInput
}

func (v *sessionView) animateSentSteer(c *ui.Context, bubble ui.Element, runID, text string) (bool, float32) {
	launch := &v.sentMessage
	match := launch.isSteer && runID != "" && runID == launch.runID && !launch.acceptedAt.IsZero() &&
		(launch.steerText == "" || strings.TrimSpace(text) == launch.steerText)
	return v.animateSentBubble(c, bubble, match)
}

func (v *sessionView) animateSentBubble(c *ui.Context, bubble ui.Element, match bool) (bool, float32) {
	launch := &v.sentMessage
	if !match {
		return false, 1
	}
	if launch.startedAt.IsZero() {
		// A send can arrive while its session or queue is hidden.
		if time.Since(launch.acceptedAt) > 1500*time.Millisecond {
			launch.acceptedAt = time.Time{}
			launch.hasTarget = false
			return false, 1
		}
		launch.startedAt = c.Now()
	}
	elapsed := c.Now().Sub(launch.startedAt)
	duration := messageLaunchDuration
	fadeDur := messageFadeDuration
	if launch.hasMedia {
		duration = mediaLaunchDuration
		fadeDur = mediaFadeDuration
	}
	reduce := c.Preferences().ReduceMotion || launch.reduceMotion
	if reduce {
		duration = messageFadeDuration
		fadeDur = messageFadeDuration
	}
	if elapsed >= duration {
		launch.acceptedAt = time.Time{}
		launch.startedAt = time.Time{}
		launch.hasTarget = false
		launch.liveProg = 1
		return false, 1
	}

	raw := clamp01(float32(elapsed) / float32(duration))
	launch.liveProg = raw
	if lb := bubble.LayoutBounds(); lb.W > 2 && lb.H > 2 {
		launch.targetRect = lb
		launch.hasTarget = true
	}

	if reduce {
		fade := clamp01(float32(elapsed) / float32(fadeDur))
		bubble.Opacity(ui.EaseOut(fade))
		c.AnimationFrame()
		return true, raw
	}

	fade := clamp01(float32(elapsed) / float32(fadeDur))
	bubble.Opacity(0.18 + 0.82*ui.EaseOut(fade))
	scaleT := messageScaleEase(raw)

	if launch.hasOrigin && launch.hasTarget {
		// Physically fly the real message bubble straight upward along the vertical launch track
		// from composer top-right -> destination bubble resting slot (zero sideways drift, zero tilt).
		p0, p1, p2 := evalSendTrajectory(launch.originRect, launch.targetRect, 0)
		var travel float32
		if launch.hasMedia {
			travel = mediaLaunchEase(raw)
		} else {
			travel = messageLaunchEase(raw)
		}
		curX, curY := quadBezierPoint(p0, p1, p2, travel)
		dx := curX - p2[0]
		dy := curY - p2[1]
		scale := 0.94 + 0.06*scaleT
		bubble.TransformOrigin(0.92, 1.0).Translate(dx, dy).Scale(scale, scale)
		c.AnimationFrame()
		return true, raw
	}

	// Frame-0 / fallback path before targetRect or composerInputRect finishes its first layout.
	if launch.hasMedia {
		travel := mediaLaunchEase(raw)
		scale := 0.94 + 0.06*scaleT
		dy := 48 * (1 - travel)
		bubble.TransformOrigin(0.92, 1.0).Translate(0, dy).Scale(scale, scale)
	} else {
		travel := messageLaunchEase(raw)
		scale := 0.94 + 0.06*scaleT
		dy := (56 + launch.lift) * (1 - travel)
		bubble.TransformOrigin(0.92, 1.0).Translate(0, dy).Scale(scale, scale)
	}
	c.AnimationFrame()
	return true, raw
}

// evalSendTrajectory computes a strictly straight vertical upward launch trajectory from the
// right side of the composer input box (P0, above the send button) directly up to the
// bottom-right edge of the destination message bubble (P2), with zero horizontal drift or overshoot.
func evalSendTrajectory(origin, target ui.Rect, convW float32) (p0, p1, p2 [2]float32) {
	rightInset := min(float32(22), target.W*0.35)
	trackX := target.X + target.W - rightInset
	if origin.W > 32 {
		trackX = clampF32(trackX, origin.X+16, origin.X+origin.W-16)
	}
	if convW > 64 {
		trackX = clampF32(trackX, 20, convW-20)
	}

	oy := origin.Y + min(origin.H*0.28, 16)
	ty := target.Y + target.H

	// Guarantee a clear vertical upward launch stroke when target sits just above the composer.
	if oy-ty < 54 {
		oy = ty + 54
	}

	p0 = [2]float32{trackX, oy}
	p2 = [2]float32{trackX, ty}
	p1 = [2]float32{trackX, (oy + ty) * 0.5}
	return p0, p1, p2
}

func quadBezierPoint(p0, p1, p2 [2]float32, u float32) (float32, float32) {
	inv := 1 - u
	x := inv*inv*p0[0] + 2*inv*u*p1[0] + u*u*p2[0]
	y := inv*inv*p0[1] + 2*inv*u*p1[1] + u*u*p2[1]
	return x, y
}

// syncQueuePromotions tracks runs observed in domain.Queued and starts a smooth
// promotion animation the moment a queued message enters the live conversation
// (either via automatic FIFO dispatch into Dispatching/Running or via "Send now" / steer).
func (s *desktop) syncQueuePromotions(c *ui.Context, v *sessionView, queued []domain.Run, reduceMotion bool) {
	if v == nil {
		return
	}
	v.sentMessage.reduceMotion = reduceMotion
	for _, anim := range v.queuePromotions {
		if anim != nil {
			anim.reduceMotion = reduceMotion
		}
	}
	now := c.Now()
	if len(queued) > 0 {
		if v.seenQueuedRuns == nil {
			v.seenQueuedRuns = make(map[string]time.Time, 8)
		}
		for _, r := range queued {
			if r.ID != "" {
				v.seenQueuedRuns[r.ID] = now
			}
		}
	}
	if s.bgResumeSnap || s.windowHidden {
		return
	}
	if !v.historySeeded {
		return
	}
	// Promotions only concern newly arrived entries. syncLiveEntryArrivals
	// records this revision after promotions have seen it on each update.
	if s.win != nil && v.knownEntries != nil && (v.arrivalsRevision == v.historyRevision || v.onlyStreamTextChangedSince(v.arrivalsRevision)) {
		return
	}
	for _, e := range v.history {
		if e.ID == "" {
			continue
		}
		if v.knownEntries != nil {
			if _, seen := v.knownEntries[e.ID]; seen {
				continue
			}
		}
		if v.knownQueuePromoted != nil {
			if _, done := v.knownQueuePromoted[e.ID]; done {
				continue
			}
		}
		switch e.Kind {
		case "input":
			if e.RunID == "" {
				continue
			}
			_, wasQueued := v.seenQueuedRuns[e.RunID]
			promotedExplicit := v.promotedRunIDs != nil && v.promotedRunIDs[e.RunID]
			if !wasQueued && !promotedExplicit {
				continue
			}
			// If this run is already playing its fresh composer send launch, let that
			// animation finish seamlessly without double-animating.
			if !v.sentMessage.acceptedAt.IsZero() && v.sentMessage.runID == e.RunID {
				delete(v.seenQueuedRuns, e.RunID)
				delete(v.promotedRunIDs, e.RunID)
				continue
			}
			// Trigger promotion animation when entering an active turn (Dispatching/Running)
			// or explicitly promoted via "Send now".
			if !promotedExplicit && !s.isRunActiveState(e.RunID) {
				delete(v.seenQueuedRuns, e.RunID)
				continue
			}
			delete(v.seenQueuedRuns, e.RunID)
			delete(v.promotedRunIDs, e.RunID)
			if v.knownQueuePromoted == nil {
				v.knownQueuePromoted = make(map[string]struct{}, 8)
			}
			v.knownQueuePromoted[e.ID] = struct{}{}
			if v.queuePromotions == nil {
				v.queuePromotions = make(map[string]*queuePromoteAnim, 4)
			}
			v.queuePromotions[e.RunID] = &queuePromoteAnim{fromQueue: true, reduceMotion: reduceMotion}
			if !reduceMotion {
				c.AnimationFrame()
			}
		case "steer":
			if v.knownQueuePromoted == nil {
				v.knownQueuePromoted = make(map[string]struct{}, 8)
			}
			v.knownQueuePromoted[e.ID] = struct{}{}
			if v.sentMessage.isSteer && !v.sentMessage.acceptedAt.IsZero() && v.sentMessage.runID == e.RunID {
				continue
			}
			if v.queuePromotions == nil {
				v.queuePromotions = make(map[string]*queuePromoteAnim, 4)
			}
			v.queuePromotions[e.ID] = &queuePromoteAnim{fromQueue: true, reduceMotion: reduceMotion}
			if !reduceMotion {
				c.AnimationFrame()
			}
		}
	}
}

// animateQueuePromotion smoothly glides a queued bubble upward into the active conversation
// as it solidifies from a dashed waiting card into a live user/steer bubble (120Hz VSync, 0 FPS at idle).
func (v *sessionView) animateQueuePromotion(c *ui.Context, bubble ui.Element, key string) (bool, float32) {
	if v == nil || key == "" || len(v.queuePromotions) == 0 {
		return false, 1
	}
	anim := v.queuePromotions[key]
	if anim == nil {
		return false, 1
	}
	if anim.startedAt.IsZero() {
		anim.startedAt = c.Now()
	}
	reduce := c.Preferences().ReduceMotion || anim.reduceMotion
	dur := queuePromoteDuration
	if reduce {
		dur = messageFadeDuration
	}
	elapsed := c.Now().Sub(anim.startedAt)
	if elapsed >= dur {
		delete(v.queuePromotions, key)
		return false, 1
	}
	raw := clamp01(float32(elapsed) / float32(dur))
	fade := clamp01(float32(elapsed) / float32(150*time.Millisecond))
	// Start at 72% opacity so the bubble maintains visual continuity from the queued card
	// rather than blinking out and back in.
	bubble.Opacity(0.72 + 0.28*ui.EaseOut(fade))
	if !reduce {
		t := queuePromoteEase(raw)
		scale := 0.96 + 0.04*t
		bubble.Translate(0, 26*(1-t)).Scale(scale, scale)
	}
	c.AnimationFrame()
	return true, raw
}

// paintBubbleLaunchSheen overlays a whisper-subtle accent ignition rim & solidifying veil
// on a newly sent or queue-promoted user bubble, dissolving cleanly to zero at progress=1.
func paintBubbleLaunchSheen(bubble ui.Element, p palette, radius float32, progress float32, fromQueue bool) {
	if progress <= 0.001 || progress >= 0.999 {
		return
	}
	glowCol := p.Accent
	if p.Mono {
		glowCol = p.TextMuted
	} else if p.Spring {
		glowCol = ui.Hex("#24B3A2")
	} else if p.Nebula {
		glowCol = p.Primary
	}
	// Skewed smooth bell peaking gently around progress=0.33 and fading smoothly to 0.
	bell := progress * (1 - progress) * (1 - progress) * 6.75
	if bell > 1 {
		bell = 1
	}
	rimAlpha := float32(0.24)
	haloAlpha := float32(0.10)
	if fromQueue {
		rimAlpha = 0.46
		haloAlpha = 0.16
	}
	bubble.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		if fromQueue && progress < 0.55 {
			veil := (1 - progress/0.55) * 0.28
			pt.Fill(r, p.Canvas.Alpha(veil), radius)
		}
		if bell > 0.01 {
			pt.Shadow(r, radius, 0, 2, 12, 0, glowCol.Alpha(haloAlpha*bell))
			pt.Stroke(r, glowCol.Alpha(rimAlpha*bell), radius, 1.4)
		}
	})
}

func (s *desktop) composer(c *ui.Context, p palette, t domain.Thread, state domain.State, v *sessionView, scrolling bool) {
	fallbackModel := s.runtimeSettings.ConfigFor(t.Runtime).Model
	if t.TaskID != "" {
		// Task & Reviewer sessions do not accept manual chat prompts,
		// but surface a compact read-only footer bar with either the read-only
		// locked model picker (R-34) or a static Reviewer model pill (R-35).
		ui.Column(c).Padding(4, 22, 16, 22).Shrink(0).PassThrough().Children(func() {
			chatLanePassThrough(c, func() {
				barBg := p.PanelOpaque
				barBd := p.Border
				ui.Row(c.Key("task-readonly-bar-"+t.ID)).FillWidth().Height(42).Padding(0, 12).Gap(8).
					Radius(12).AlignItems(ui.Center).Background(barBg).Border(1, barBd).Children(func() {
					if t.Role == "reviewer" {
						ui.Text(c, s.tr("Reviewer")+" · "+s.tr("Read-only")).FontSize(11.5).FontWeight(560).
							TextColor(p.TextMuted).SingleLine()
					} else {
						ui.Text(c, fmt.Sprintf(s.tr("Task session locked to %s · Read-only"), runtimeName(t.Runtime))).
							FontSize(11.5).FontWeight(560).TextColor(p.Warning).SingleLine().Ellipsis("…").MinWidth(0)
					}
					ui.Spacer(c)
					if t.Role == "reviewer" {
						shown := displayModelName(s, t.Runtime, t.Model, fallbackModel)
						ui.Row(c).Height(26).Padding(0, 9, 0, 5).Gap(6).Radius(13).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.Border).Shrink(0).Children(func() {
							agentTileBadge(c, t.Runtime, p.Dark, 16, false)
							ui.Text(c, shown).FontSize(11.5).FontWeight(540).
								TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(164)
						})
					} else {
						s.composerModelPopover(c, p, composerPickerOpts{
							Key:            "composer-model-" + t.ID,
							AllowSwitchRT:  false,
							ReadOnly:       true,
							Disabled:       false,
							RuntimeID:      t.Runtime,
							Model:          t.Model,
							FallbackModel:  fallbackModel,
							Effort:         s.effectiveThreadEffort(t),
							ModelEfforts:   t.ModelEfforts,
							SpeedTier:      s.effectiveThreadSpeed(t),
							Orchestrator:   t.Orchestrator,
							PermissionMode: s.effectiveThreadMode(t),
							QuickOpen:      &s.effortPopOpen,
							FullOpen:       &s.modelPopOpen,
						})
					}
				})
			})
		})
		return
	}
	activeRun, running := s.active(t.ID)
	canSteer := running && activeRun.State == domain.Running && activeRun.Kind == "agent" && domain.RuntimeSupportsSteer(t.Runtime) && t.TaskID == ""
	placeholder := s.tr("Ask anything…")
	if canSteer {
		placeholder = s.tr("Type a message to queue or steer…")
	} else if running {
		placeholder = s.tr("Type a message to queue…")
	}
	now := c.Now()
	if running {
		// Low-cost 1Hz timer ONLY while running (zero GPU redraws when idle!).
		c.After(time.Second)
	}
	sessionStats := s.computeSessionStats(t, v, activeRun, running, now)

	if s.speedPopOpen {
		s.effortPopOpen = false
		s.modelPopOpen = true
		s.speedPopOpen = false
	}

	ui.Column(c).Padding(4, 22, 18, 22).Shrink(0).PassThrough().Children(func() {
		chatLanePassThrough(c, func() {
			cardRad := floatingDockRadius(p)
			// MinHeight(115) keeps glass.Glass blur >= 4.025px at 1x scale so MyGo's
			// BackdropOf uses down=2 (26 taps/px, ~0.70M taps) instead of down=1 (50 taps/px,
			// 5.38M taps) — a ~7.7x reduction in composer blur texture fetches while keeping
			// 100% live Liquid Glass refraction and blur during scrolling.
			card := ui.Column(c.Key("composer-card-" + t.ID)).FillWidth().MinHeight(115).Radius(cardRad).Transition(p.Transition)
			dragOver := s.handleComposerDrop(card, &v.attachments)
			focused := card.FocusWithin()
			cardTint := floatingDockGlassTint(p, focused)
			_ = scrolling
			if s.themeWave.active {
				card.Material(translucentDockMaterial(p, cardTint, p.PanelOpaque))
			} else {
				card.Material(liquidDockMaterial(p, cardTint, p.PanelOpaque, 0.46, false))
			}
			paintComposerChrome(card, p, focused, dragOver, cardRad, true)

			var sessSlashTarget slashMenuTarget
			sessSlashTarget = slashMenuTarget{
				keyPrefix: "sess-" + t.ID,
				isNew:     false,
				threadID:  t.ID,
				runtimeID: t.Runtime,
				worktree:  t.Worktree,
				draft:     &v.draft,
				skills:    &v.skills,
				menu:      &v.slashMenu,
				onDraft:   func() { s.changeDraft(t.ID) },
				onSend: func() {
					if !s.tryExecuteHostSlashCommand(sessSlashTarget) {
						s.send(t.ID)
					}
				},
			}
			sessMentionTarget := agentMentionTarget{
				keyPrefix:   "sess-" + t.ID,
				runtimeID:   t.Runtime,
				draft:       &v.draft,
				delegations: &v.delegations,
				menu:        &v.agentMentionMenu,
				onDraft:     func() { s.changeDraft(t.ID) },
				onChange: func() {
					v.delegationsGen++
					s.changeDraft(t.ID)
				},
			}

			card.Children(func() {
				// Paint text and controls cleanly over the frosted glass composer surface.
				ui.Column(c).FillWidth().Radius(cardRad).Clip().Children(func() {
					ui.Column(c).FillWidth().Gap(8).Padding(13, 15, 11, 15).Children(func() {
						if dragOver && p.Nebula {
							ui.Row(c).FillWidth().Padding(6, 10).Gap(7).Radius(8).AlignItems(ui.Center).
								Background(p.Accent.Alpha(0.11)).Border(1, p.Accent.Alpha(0.45)).Children(func() {
								ui.Icon(c, kubai.Upload()).FontSize(13).TextColor(p.Accent).Shrink(0)
								ui.Text(c, s.tr("Drop to attach files (paste or drag supported)")).FontSize(11.5).FontWeight(560).TextColor(p.Accent).SingleLine()
							})
						}
						s.composerAnnotationsStrip(c, p, t, v)
						s.composerDelegationsStrip(c, p, "sess-"+t.ID, &v.delegations, &v.agentMentionMenu, sessMentionTarget.onChange)
						s.composerSkillsStrip(c, p, "sess-"+t.ID, &v.skills)
						s.composerAttachmentsStrip(c, p, "sess-"+t.ID, &v.attachments)
						editor := *ui.Local(card, "draftEditor", func() *composerDraftEditor { return &composerDraftEditor{} })
						in := editor.textArea(c.Key("compose-"+t.ID), p, &v.draft, func() { s.changeDraft(t.ID) }).
							Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 0).
							FontSize(p.ChatFontSize).LineHeight(1.55).TextColor(p.Text).FocusRing(false).
							OnPaste(func(pasted string) bool {
								return s.handleComposerPaste(c, &v.attachments, pasted)
							}).
							OnTextKey(editor.keyHandler(&v.draft, func(key ui.TextKey) bool {
								if s.handleComposerCompletionKey(key, sessMentionTarget, sessSlashTarget) {
									return true
								}
								if key.Key != ui.KeyEnter || !s.connected || v.sending {
									return false
								}
								if key.Mods == ui.Alt && canSteer {
									text := strings.TrimSpace(v.draft)
									if !validSteerDraft(t.Runtime, v) {
										return true
									}
									v.draft, v.editingDraft = text, true
									s.steer(t.ID, activeRun.ID)
									return true
								}
								if key.Mods != 0 && key.Mods != ui.Cmd {
									return false
								}
								text := strings.TrimSpace(v.draft)
								if (text == "" && len(v.attachments) == 0 && len(v.skills) == 0 && len(v.delegations) == 0 && len(v.annotations) == 0) ||
									len(formatAnnotationsForPrompt(v.annotations, text)) > app.MaxInput {
									return true
								}
								v.draft, v.editingDraft = text, true
								if s.tryExecuteHostSlashCommand(sessSlashTarget) {
									return true
								}
								s.send(t.ID)
								return true
							}))
						if v.slashMenu.refocusInput || v.agentMentionMenu.refocusInput || v.annotationsFocusComposer {
							v.slashMenu.refocusInput = false
							v.agentMentionMenu.refocusInput = false
							v.annotationsFocusComposer = false
							in.Focus()
						}
						if r := in.LayoutBounds(); r.W > 4 && r.H > 4 {
							v.composerInputRect = r
						} else if r := card.LayoutBounds(); r.W > 4 && r.H > 4 {
							v.composerInputRect = r
						}

						// Toolbar order (R-38 + Q-03): [Attachment] [Speed] [Permission] [Commands] — Spacer — [Context] [Model Capsule] [Send]
						ui.Row(c).FillWidth().MinWidth(0).Gap(4).AlignItems(ui.Center).Children(func() {
							s.composerAttachmentButton(c, p, "composer-attach-"+t.ID, 26, &v.attachments)
							s.composerSpeedToolbarBtn(c, p, "composer-speed-"+t.ID, t.Runtime, t.Model, s.effectiveThreadSpeed(t), &s.composerSpeedMenuOpen, !s.connected || running || t.TaskID != "" || t.Role == "reviewer", func(next domain.ServiceTier) {
								tier := next
								s.updateThreadConfig(t.ID, nil, nil, nil, nil, &tier)
							})
							s.composerPermToolbarBtn(c, p, "composer-perm-"+t.ID, s.effectiveThreadMode(t), &s.composerPermMenuOpen, !s.connected || t.TaskID != "" || t.Role == "reviewer", func(next domain.PermissionMode) {
								s.setThreadMode(t.ID, next)
							})
							if !p.Nebula { // v10 design toolbar: attach · speed · permission only
								s.composerCommandToolbarButtons(c, p, sessSlashTarget, 26)
							}

							ui.Spacer(c)

							// Crisp circular Context Window Gauge pill (click for detailed occupancy popover)
							s.composerContextPill(c, p, t, sessionStats)

							// Model picker capsule (v10/v11-light) or static Reviewer tag (R-35).
							if t.Role != "reviewer" {
								pickerDisabled := !s.connected || running
								disabledReason := ""
								if !s.connected {
									disabledReason = s.tr("Backend disconnected · Reconnect to switch agent / model")
								} else if running {
									disabledReason = s.tr("Running · Finish current turn to switch agent / model / level")
								}
								s.composerModelPopover(c, p, composerPickerOpts{
									Key:            "composer-model-" + t.ID,
									AllowSwitchRT:  t.TaskID == "",
									ReadOnly:       t.TaskID != "",
									Disabled:       pickerDisabled,
									DisabledReason: disabledReason,
									RuntimeID:      t.Runtime,
									Model:          t.Model,
									FallbackModel:  fallbackModel,
									Effort:         s.effectiveThreadEffort(t),
									ModelEfforts:   t.ModelEfforts,
									SpeedTier:      s.effectiveThreadSpeed(t),
									Orchestrator:   t.Orchestrator,
									PermissionMode: s.effectiveThreadMode(t),
									QuickOpen:      &s.effortPopOpen,
									FullOpen:       &s.modelPopOpen,
									OnSelectModel: func(chosenRT string, chosen string) {
										targetRT := t.Runtime
										var rtPtr *string
										var tierPtr *domain.ServiceTier
										m := chosen
										if chosenRT != "" && chosenRT != t.Runtime {
											rt := chosenRT
											rtPtr = &rt
											targetRT = rt
											if !domain.RuntimeSupportsSpeed(rt) && t.ServiceTier != domain.TierDefault {
												defTier := domain.TierDefault
												tierPtr = &defTier
											}
										}
										if domain.RuntimeSupportsSpeed(targetRT) {
											selected := t.ServiceTier
											if selected == domain.TierDefault {
												selected = s.runtimeSettings.ConfigFor(targetRT).ServiceTier
											}
											if target, ok := s.findModel(targetRT, m); ok && !target.SupportsServiceTier(selected) {
												next := s.defaultServiceTierForModel(targetRT, m)
												tierPtr = &next
											}
										}
										// Section 4.2 (R-30/R-31/R-32): resolve target effort for both cross-agent and same-agent switches.
										curEff := s.resolvedEffort(t.Runtime, s.effectiveModelID(t.Runtime, t.Model, fallbackModel), s.effectiveThreadEffort(t))
										nextEff := s.resolveEffortOnModelSelect(t.ModelEfforts, targetRT, m, curEff)
										effPtr := &nextEff
										s.updateThreadConfig(t.ID, rtPtr, &m, effPtr, nil, tierPtr)
									},
									OnSelectEffort: func(next domain.EffortLevel) {
										lvl := next
										s.updateThreadConfig(t.ID, nil, nil, &lvl, nil, nil)
									},
									OnSelectSpeed: func(next domain.ServiceTier) {
										tier := next
										s.updateThreadConfig(t.ID, nil, nil, nil, nil, &tier)
									},
									OnSelectOrchestrator: func(next *domain.OrchestratorConfig) {
										s.setThreadOrchestrator(t.ID, next)
									},
									OnSelectMode: func(next domain.PermissionMode) {
										s.setThreadMode(t.ID, next)
									},
								})
							} else {
								shown := displayModelName(s, t.Runtime, t.Model, fallbackModel)
								ui.Row(c).Height(26).Padding(0, 9, 0, 5).Gap(6).Radius(13).AlignItems(ui.Center).
									Background(p.Surface).Border(1, p.Border).Shrink(0).Children(func() {
									agentTileBadge(c, t.Runtime, p.Dark, 16, false)
									ui.Text(c, shown).FontSize(11.5).FontWeight(540).
										TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(164)
								})
							}

							hasTextDraft := strings.TrimSpace(v.draft) != ""
							hasDraft := hasTextDraft || len(v.attachments) > 0 || len(v.skills) > 0 || len(v.delegations) > 0 || len(v.annotations) > 0
							validDraft := hasDraft && len(formatAnnotationsForPrompt(v.annotations, v.draft)) <= app.MaxInput
							validSteer := validSteerDraft(t.Runtime, v)
							canStop := running && activeRun.State != domain.NeedsReconcile
							stopping := activeRun.State == domain.Cancelling

							// Composer bottom-right action cluster:
							// - Running + empty draft: the primary circular slot IS the crisp Stop button!
							// - Running + draft typed: compact Steer (Codex) + compact Stop + primary Queue/Send button!
							// - Idle: primary circular Send button.
							if canStop && !hasDraft {
								stopRad := float32(8)
								if p.Nebula {
									stopRad = 15
								}
								stopBtn := ui.ButtonBase(c.Key("stop-run-primary")).Label(s.tr("Stop generation")).Disabled(stopping).
									Size(30, 30).Radius(stopRad).Center().Shrink(0).Transition(p.Transition)
								if stopping {
									stopBtn.Background(p.Danger.Alpha(0.35)).Cursor(ui.CursorNotAllowed)
								} else if p.Nebula {
									bg := p.Danger.Alpha(0.16)
									bd := p.Danger.Alpha(0.42)
									if stopBtn.Pressed() {
										bg = p.Danger.Alpha(0.28)
									} else if stopBtn.Hovered() {
										bg = p.Danger.Alpha(0.24)
										bd = p.Danger.Alpha(0.60)
									}
									stopBtn.Background(bg).Border(1, bd).Cursor(ui.CursorPointer)
								} else {
									bg := p.Danger
									if stopBtn.Pressed() {
										bg = p.Danger.Mix(ui.RGB(0, 0, 0), 0.16)
									} else if stopBtn.Hovered() {
										bg = p.Danger.Mix(ui.RGB(0, 0, 0), 0.08)
									}
									stopBtn.Background(bg).TextColor(ui.RGB(255, 255, 255)).Cursor(ui.CursorPointer)
								}
								stopBtn.Children(func() {
									sqCol := ui.RGB(255, 255, 255)
									if p.Nebula {
										sqCol = p.Danger
									}
									if stopping {
										paintSpinningIcon(c, "stop-spin-"+t.ID, kubai.LoaderCircle(), 14, 14, sqCol, time.Second, c.Preferences().ReduceMotion || s.prefs.ReduceMotion)
									} else {
										ui.Box(c).Size(9, 9).Radius(2).Background(sqCol)
									}
								}).OnClick(func() { s.changeRun("run.cancel", activeRun.ID) })
								overlay.Tooltip(c, stopBtn, s.tr("Stop generation (Esc)"), overlay.TooltipProps{})
							} else {
								if canStop {
									if canSteer {
										steerDisabled := !s.connected || v.sending || !validSteer
										steerBtn := ui.ButtonBase(c.Key("steer-run")).Label(s.tr("Steer now")).
											Disabled(steerDisabled).
											Height(28).Padding(0, 7.5).Gap(4).Radius(8).AlignItems(ui.Center).Shrink(0).
											Background(p.SurfaceHover).Border(1, p.Border).
											Cursor(ui.CursorPointer).Transition(p.Transition)
										if steerBtn.Hovered() && !steerDisabled {
											steerBtn.Background(p.AccentSurface).BorderColor(p.Accent.Alpha(0.42))
										}
										steerBtn.Children(func() {
											ui.Icon(c, kubai.CornerDownRight()).FontSize(12).TextColor(p.Accent).Shrink(0)
											ui.Text(c, s.tr("Steer short")).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine()
										}).OnClick(func() { s.steer(t.ID, activeRun.ID) })
										overlay.Tooltip(c, steerBtn, s.tr("Inject as steering message into active turn"), overlay.TooltipProps{Hotkey: "alt+enter"})
									}

									stopBtn := ui.ButtonBase(c.Key("stop-run-compact")).Label(s.tr("Stop generation")).Disabled(stopping).
										Size(30, 30).Radius(8).Center().Shrink(0).Transition(p.Transition)
									if stopping {
										stopBtn.Background(p.DangerSurface.Alpha(0.5)).Border(1, p.Danger.Alpha(0.2)).Cursor(ui.CursorNotAllowed)
									} else {
										bg := p.DangerSurface
										bd := p.Danger.Alpha(0.32)
										if stopBtn.Pressed() {
											bg = p.Danger.Alpha(0.24)
											bd = p.Danger.Alpha(0.55)
										} else if stopBtn.Hovered() {
											bg = p.Danger.Alpha(0.18)
											bd = p.Danger.Alpha(0.48)
										}
										stopBtn.Background(bg).Border(1, bd).Cursor(ui.CursorPointer)
									}
									stopBtn.Children(func() {
										if stopping {
											paintSpinningIcon(c, "stop-compact-spin-"+t.ID, kubai.LoaderCircle(), 14, 13.5, p.Danger, time.Second, c.Preferences().ReduceMotion || s.prefs.ReduceMotion)
										} else {
											ui.Box(c).Size(9, 9).Radius(2).Background(p.Danger)
										}
									}).OnClick(func() { s.changeRun("run.cancel", activeRun.ID) })
									overlay.Tooltip(c, stopBtn, s.tr("Stop generation"), overlay.TooltipProps{})
								}

								label := s.tr("Send")
								if running || state == domain.Dispatching || state == domain.Running || state == domain.Cancelling || state == domain.NeedsReconcile {
									label = s.tr("Queue message")
								}
								disabled := !s.connected || !validDraft || v.sending

								sendRad := float32(8)
								if p.Nebula {
									sendRad = 15
								}
								sendBtn := ui.ButtonBase(c.Key("send-message")).Label(label).Disabled(disabled).
									Size(30, 30).Radius(sendRad).Center().Shrink(0).Transition(p.Transition)
								styleComposerSendButton(sendBtn, p, disabled, sendRad)
								sendBtn.Children(func() {
									if v.sending {
										paintSpinningIcon(c, "send-spin-"+t.ID, kubai.LoaderCircle(), 15, 15, p.TextSubtle, time.Second, c.Preferences().ReduceMotion || s.prefs.ReduceMotion)
									} else {
										ui.Icon(c, kubai.ArrowUp()).FontSize(15)
									}
								}).OnClick(func() {
									if !s.tryExecuteHostSlashCommand(sessSlashTarget) {
										s.send(t.ID)
									}
								})
								sendTip := label
								if !s.connected {
									sendTip = s.tr("Backend disconnected · Reconnecting…")
								}
								overlay.Tooltip(c, sendBtn, sendTip, overlay.TooltipProps{Hotkey: "enter"})
							}
						})
					})
				})
			})
			if winW, _ := c.Size(); winW < atelierCompactShellThreshold && sessionStats.HasData {
				ui.Row(c).FillWidth().Padding(4, 2, 0, 2).Justify(ui.End).AlignItems(ui.Center).Children(func() {
					s.sessionTelemetryPill(c, p, t, sessionStats, activeRun, running, false)
				})
			}
			s.composerAgentMentionMenu(c, p, card, sessMentionTarget)
			s.composerSlashMenu(c, p, card, sessSlashTarget)
		})
	})
}

func paintComposerChrome(card ui.Element, p palette, focused, dragOver bool, rad float32, hasInnerFill bool) {
	activeFocus := focused && !dragOver
	focusT := card.AnimateTo("composer-focus-glow", boolToF32(activeFocus), ui.Animation{
		Duration:  200 * time.Millisecond,
		NonMotion: true,
	})
	// One-shot marquee sweep on focus activation; resets immediately on blur so the next
	// focus always replays a crisp single lap, then stays settled at steady glow (0 idle fps).
	sweepDur := composerMarqueeSweepDuration
	if !activeFocus {
		sweepDur = time.Millisecond
	}
	sweepT := card.AnimateTo("composer-focus-sweep", boolToF32(activeFocus), ui.Animation{
		Duration: sweepDur,
		Ease:     ui.Linear,
	})

	if !p.Nebula {
		borderCol := p.Border
		shadowCol := ui.RGBA(9, 9, 11, 0.04)
		if p.Dark {
			borderCol = p.BorderStrong.Alpha(0.85)
			shadowCol = ui.RGBA(0, 0, 0, 0.30)
		}
		if dragOver {
			borderCol = p.Accent
			shadowCol = p.Accent.Alpha(0.16)
		} else if focusT > 0.5 {
			borderCol = ui.Transparent
		}
		if !hasInnerFill {
			card.Background(p.SurfaceRaised)
		}
		card.Border(1, borderCol).Shadow(0, 2, 10, 0, shadowCol)
		if focusT > 0.005 {
			card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
				paintComposerFocusGlow(pt, r, rad, p, activeFocus, focusT, sweepT)
			})
		}
		return
	}

	if p.Mono {
		idleBg := ui.RGBA(255, 255, 255, 0.84)
		focusBg := ui.RGBA(255, 255, 255, 0.94)
		if p.Dark {
			idleBg = ui.RGBA(32, 35, 42, 0.72)
			focusBg = ui.RGBA(38, 41, 49, 0.84)
		}
		if !hasInnerFill {
			if focused {
				card.Background(focusBg)
			} else {
				card.Background(idleBg)
			}
		}
		if dragOver {
			card.Background(p.SurfaceRaised).Border(1.5, p.Text.Alpha(0.42)).Shadow(0, 8, 26, 0, floatingDockGlassShadow(p))
			return
		}
		idleBd := floatingDockGlassBorder(p)
		shCol := floatingDockGlassShadow(p)
		if focused {
			card.Border(1, ui.Transparent).Shadow(0, 10, 30, 0, shCol)
		} else {
			card.Border(1, idleBd.Alpha(1-focusT*0.75)).Shadow(0, 8, 26, 0, shCol)
		}
		card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			idleVis := 1 - focusT
			if idleVis > 0.01 {
				paintFloatingDockTopCatchlight(pt, r, p, idleVis)
			}
			if focusT > 0.005 {
				paintComposerFocusGlow(pt, r, rad, p, activeFocus, focusT, sweepT)
			}
		})
		return
	}

	if p.Spring {
		idleBg := ui.RGBA(248, 252, 250, 0.74)
		focusBg := ui.RGBA(253, 255, 254, 0.86)
		if p.Dark {
			idleBg = ui.RGBA(22, 30, 44, 0.74)
			focusBg = ui.RGBA(26, 35, 52, 0.86)
		}
		if !hasInnerFill {
			if focused {
				card.Background(focusBg)
			} else {
				card.Background(idleBg)
			}
		}
		if dragOver {
			card.Background(p.AccentFill.Alpha(0.08)).Border(1.5, p.AccentFill.Alpha(0.60)).Shadow(0, 8, 26, 0, floatingDockGlassShadow(p))
			return
		}
		idleBd := floatingDockGlassBorder(p)
		shCol := floatingDockGlassShadow(p)
		if focused {
			haloA := float32(0.14)
			if p.Dark {
				haloA = 0.12
			}
			card.Border(1, ui.Transparent).Shadow(0, 10, 30, 0, p.AccentFill.Alpha(haloA))
		} else {
			card.Border(1, idleBd.Alpha(1-focusT*0.75)).Shadow(0, 8, 26, 0, shCol)
		}
		card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			idleVis := 1 - focusT
			if idleVis > 0.01 {
				paintFloatingDockTopCatchlight(pt, r, p, idleVis)
			}
			if focusT > 0.005 {
				paintComposerFocusGlow(pt, r, rad, p, activeFocus, focusT, sweepT)
			}
		})
		return
	}

	// Nebula Glass composer chrome — sculpted frosted glass dock with directional catchlight.
	idleBg := ui.RGBA(244, 243, 252, 0.74)
	focusBg := ui.RGBA(250, 249, 255, 0.86)
	if p.Dark {
		idleBg = ui.RGBA(22, 17, 50, 0.74)
		focusBg = ui.RGBA(26, 20, 58, 0.86)
	}
	if !hasInnerFill {
		if focused {
			card.Background(focusBg)
		} else {
			card.Background(idleBg)
		}
	}
	if dragOver {
		card.Background(p.Accent.Alpha(0.07)).Border(1.5, p.Accent.Alpha(0.65)).Shadow(0, 8, 26, 0, floatingDockGlassShadow(p))
		return
	}
	idleBd := floatingDockGlassBorder(p)
	shCol := floatingDockGlassShadow(p)
	if focused {
		card.Border(1, ui.Transparent).Shadow(0, 10, 30, 0, p.PrimaryFill.Alpha(0.20))
	} else {
		card.Border(1, idleBd.Alpha(1-focusT*0.75)).Shadow(0, 8, 26, 0, shCol)
	}
	card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		idleVis := 1 - focusT
		if idleVis > 0.01 {
			paintFloatingDockTopCatchlight(pt, r, p, idleVis)
		}
		if focusT > 0.005 {
			paintComposerFocusGlow(pt, r, rad, p, activeFocus, focusT, sweepT)
		}
	})
}

func styleComposerSendButton(btn ui.Element, p palette, disabled bool, rad float32) {
	if !p.Nebula {
		if disabled {
			btn.Background(p.SurfaceHover).Border(1, p.BorderSubtle).TextColor(p.TextSubtle).Cursor(ui.CursorNotAllowed)
			return
		}
		bg := p.Primary
		if btn.Pressed() {
			bg = p.PrimaryPressed
		} else if btn.Hovered() {
			bg = p.PrimaryHover
		}
		btn.Background(bg).Border(1, ui.Transparent).TextColor(p.PrimaryFg).Cursor(ui.CursorPointer)
		return
	}

	if disabled {
		offBg := ui.RGBA(34, 26, 82, 0.08)
		if (p.Spring || p.Mono) && !p.Dark {
			offBg = ui.RGBA(35, 41, 53, 0.08)
		} else if p.Dark {
			offBg = ui.RGBA(255, 255, 255, 0.08)
		}
		btn.Background(offBg).Border(1, ui.Transparent).TextColor(p.TextSubtle).Cursor(ui.CursorNotAllowed)
		return
	}
	btn.TextColor(ui.Hex("#FFFFFF")).Cursor(ui.CursorPointer)
	pressed := btn.Pressed()
	hovered := btn.Hovered()
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		c0, c1 := p.SendGrad[0], p.SendGrad[1]
		if pressed {
			c0 = c0.Mix(ui.Hex("#000000"), 0.14)
			c1 = c1.Mix(ui.Hex("#000000"), 0.14)
		} else if hovered {
			c0 = c0.Mix(ui.Hex("#FFFFFF"), 0.08)
			c1 = c1.Mix(ui.Hex("#FFFFFF"), 0.08)
		}
		pt.Shadow(r, rad, 0, 4, 14, 0, p.PrimaryFill.Alpha(0.45))
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Oklab: true,
			Stops: []ui.GradientStop{
				{Color: c0, At: 0},
				{Color: c1, At: 1},
			},
		}, rad)
		paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
			ui.RGBA(255, 255, 255, 0.12),
			ui.RGBA(255, 255, 255, 0.36),
		)
	})
}

func (s *desktop) approval(c *ui.Context, p palette, a domain.Approval) {
	s.approvalCard(c, p, a)
}
