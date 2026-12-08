package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

const composerActionSize float32 = 30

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

func (v *sessionView) animateSentMessage(bubble ui.Element, runID string) *ui.Animated {
	launch := &v.sentMessage
	if launch.isSteer || runID == "" || runID != launch.runID {
		return nil
	}
	return v.animateSentBubble(bubble)
}

func validSteerDraft(runtime string, v *sessionView) bool {
	return canSubmitSteer(runtime, formatAnnotationsForPrompt(v.annotations, v.draft),
		len(v.attachments)+len(v.skills)+len(v.delegations) > 0)
}

func canSubmitSteer(runtime, text string, structured bool) bool {
	text = strings.TrimSpace(text)
	return (text != "" || structured) && (runtime == "codex" || !structured) && len(text) <= app.MaxInput
}

func (v *sessionView) animateSentSteer(bubble ui.Element, runID, text string) *ui.Animated {
	launch := &v.sentMessage
	if !launch.isSteer || runID == "" || runID != launch.runID ||
		(launch.steerText != "" && strings.TrimSpace(text) != launch.steerText) {
		return nil
	}
	return v.animateSentBubble(bubble)
}

func (v *sessionView) animateSentBubble(bubble ui.Element) *ui.Animated {
	c := ui.Current()
	launch := v.sentMessage
	if launch.acceptedAt.IsZero() {
		return nil
	}
	if launch.startedAt.IsZero() {
		if time.Since(launch.acceptedAt) > 1500*time.Millisecond {
			return nil
		}
		launch.startedAt = c.Now()
		v.sentMessage.startedAt = launch.startedAt
	}
	duration, fadeDuration, travel := messageLaunchDuration, messageFadeDuration, messageLaunchEase
	distance := 56 + launch.lift
	if launch.hasMedia {
		duration, fadeDuration, travel = mediaLaunchDuration, mediaFadeDuration, mediaLaunchEase
		distance = 48
	}
	reduce := ui.Untrack(c.Preferences).ReduceMotion || launch.reduceMotion
	if reduce {
		duration, fadeDuration = messageFadeDuration, messageFadeDuration
	}
	elapsed := max(0, c.Now().Sub(launch.startedAt))
	if elapsed >= duration {
		return nil
	}
	prog := startChatAnimation(float32(elapsed)/float32(duration), ui.Animation{
		Duration:  duration - elapsed,
		Ease:      ui.Linear,
		NonMotion: true,
	})
	bubble.Style(ui.LiveOpacity(func() float32 {
		fade := ui.EaseOut(clamp01(prog.Get() * float32(duration) / float32(fadeDuration)))
		if reduce {
			return fade
		}
		return 0.18 + 0.82*fade
	}))
	if !reduce {
		size := bubble.Size()
		bubble.Style(ui.LivePose(func() style.Transform {
			_ = size.Get()
			raw := prog.Get()
			if raw >= 1 {
				return style.Transform{}
			}
			x, y := float32(0), distance*(1-travel(raw))
			if target := bubble.LayoutBounds(); launch.hasOrigin && target.W > 2 && target.H > 2 {
				p0, p1, p2 := evalSendTrajectory(launch.originRect, target, 0)
				x, y = quadBezierPoint(p0, p1, p2, travel(raw))
				x, y = x-p2[0], y-p2[1]
			}
			return style.Transform{
				X: x, Y: y, Scale: 0.94 + 0.06*messageScaleEase(raw),
				OriginX: style.Frac(0.92), OriginY: style.Frac(1),
			}
		}))
	}
	ui.Watch(prog.Get, func(raw, _ float32) {
		if v.sentMessage.acceptedAt != launch.acceptedAt {
			return
		}
		v.sentMessage.liveProg = raw
		if target := bubble.LayoutBounds(); target.W > 2 && target.H > 2 {
			v.sentMessage.targetRect, v.sentMessage.hasTarget = target, raw < 1
		}
		if raw >= 1 {
			v.sentMessage.acceptedAt = time.Time{}
		}
	})
	return prog
}

// startChatAnimation starts after the view has mounted and cancels a pending
// start if the row goes away before the callback runs.
func startChatAnimation(initial float32, animation ui.Animation) *ui.Animated {
	prog := ui.NewAnimated(initial, animation)
	cancel := ui.Current().After(0, func() { prog.Set(1) })
	ui.OnCleanup(cancel)
	return prog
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
func (s *desktop) syncQueuePromotions(v *sessionView, queued []domain.Run, reduceMotion bool) {
	c := ui.Current()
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
	if s.win != nil && v.knownEntries != nil && (v.arrivalsRevision == v.historyRevision || v.onlyStreamContentChangedSince(v.arrivalsRevision)) {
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
		}
	}
}

func (v *sessionView) animateQueuePromotion(bubble ui.Element, key string) *ui.Animated {
	anim := v.queuePromotions[key]
	if anim == nil {
		return nil
	}
	c := ui.Current()
	if anim.startedAt.IsZero() {
		anim.startedAt = c.Now()
	}
	reduce := ui.Untrack(c.Preferences).ReduceMotion || anim.reduceMotion
	duration := queuePromoteDuration
	if reduce {
		duration = messageFadeDuration
	}
	elapsed := max(0, c.Now().Sub(anim.startedAt))
	if elapsed >= duration {
		delete(v.queuePromotions, key)
		return nil
	}
	prog := startChatAnimation(float32(elapsed)/float32(duration), ui.Animation{
		Duration: duration - elapsed, Ease: ui.Linear, NonMotion: true,
	})
	bubble.Style(ui.LiveOpacity(func() float32 {
		fade := clamp01(prog.Get() * float32(duration) / float32(150*time.Millisecond))
		return 0.72 + 0.28*ui.EaseOut(fade)
	}))
	if !reduce {
		bubble.Style(ui.LivePose(func() style.Transform {
			t := queuePromoteEase(prog.Get())
			return style.Transform{Y: 26 * (1 - t), Scale: 0.96 + 0.04*t}
		}))
	}
	ui.Watch(prog.Settled, func(settled, _ bool) {
		if settled && prog.Peek() >= 1 && v.queuePromotions[key] == anim {
			delete(v.queuePromotions, key)
		}
	})
	return prog
}

func (s *desktop) paintBubbleLaunchSheen(bubble ui.Element, radius float32, progress *ui.Animated, fromQueue bool) {
	s.paintBubbleOverlay(nil, bubble, "", radius, [4]float32{radius, radius, radius, radius}, progress, fromQueue)
}

// paintBubbleOverlay unifies the one-shot send/queue-promotion sheen and the
// conversation-navigator arrival highlight into a single DrawOver callback on
// message bubbles so neither overwrites the other and the highlight contours the
// bubble itself with zero layout shift.
func (s *desktop) paintBubbleOverlay(
	v *sessionView,
	bubble ui.Element,
	entryID string,
	sheenRadius float32,
	highlightRadii [4]float32,
	progress *ui.Animated,
	fromQueue bool,
) {
	hasNav := v != nil && entryID != ""
	if progress == nil && !hasNav {
		return
	}
	var vrx *sessionSignals
	if hasNav {
		vrx = v.rxInit()
	}
	prevActive := false
	ui.Effect(func() {
		active := hasNav && vrx.navHighlightSel.Is(entryID)
		if progress != nil {
			_ = progress.Get()
			_ = s.pal()
			bubble.Repaint()
			prevActive = active
			return
		}
		if active {
			_ = s.pal()
		}
		if active || prevActive {
			bubble.Repaint()
			prevActive = active
		}
	})
	bubble.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		if progress != nil {
			k := progress.Peek()
			if k > 0.001 && k < 0.999 && !pt.ReduceMotion() && !s.rxInit().reduceMotion.Peek() {
				p := s.palPeek()
				glow := p.Accent
				switch {
				case p.Mono:
					glow = p.TextMuted
				case p.Spring:
					glow = style.Hex("#24B3A2")
				case p.Nebula:
					glow = p.Primary
				}
				rim, halo := float32(0.24), float32(0.10)
				if fromQueue {
					rim, halo = 0.46, 0.16
					if k < 0.55 {
						pt.Fill(r, p.Canvas.Alpha((1-k/0.55)*0.28), sheenRadius)
					}
				}
				bell := min(1, k*(1-k)*(1-k)*6.75)
				if bell > 0.01 {
					pt.Shadow(r, sheenRadius, 0, 2, 12, 0, glow.Alpha(halo*bell))
					pt.Border(r, glow.Alpha(rim*bell), 1.4, sheenRadius)
				}
			}
		}
		if hasNav && vrx.navHighlightKey.Peek() == entryID {
			paintNavBubbleHighlight(pt, r, s.palPeek(), highlightRadii)
		}
	})
}

// composer keeps the editor mounted while the active run and model controls change.
func (s *desktop) composer(thread func() domain.Thread, v *sessionView) {
	ui.Show(func() bool { return thread().TaskID != "" }, func() {
		ui.Dynamic(func() { s.taskComposer(s.pal(), thread()) })
	}, func() {
		s.sessionComposer(thread, v)
	})
}

func (s *desktop) taskComposer(p palette, t domain.Thread) {
	fallbackModel := s.runtimeSettings.ConfigFor(t.Runtime).Model
	ui.Column().Style(style.Padding(4, 22, 16, 22), style.NoShrink(true)).PassThrough(true).Children(func() {
		chatLanePassThrough(func() {
			ui.Row().Key("task-readonly-bar-"+t.ID).Style(
				style.Width(style.Fill), style.Height(42), style.Padding(0, 12), style.Gap(8), style.Radius(12),
				style.Align(style.Center), style.Background(p.PanelOpaque), style.BorderWidth(1), style.BorderColor(p.Border),
			).Children(func() {
				if t.Role == "reviewer" {
					ui.Text(func() string { return s.trSig("Reviewer")() + " · " + s.trSig("Read-only")() }).
						Style(style.FontSize(11.5), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true))
				} else {
					ui.Text(func() string {
						return fmt.Sprintf(s.trSig("Task session locked to %s · Read-only")(), runtimeName(t.Runtime))
					}).
						Style(style.FontSize(11.5), style.FontWeight(560), style.TextColor(p.Warning), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
				}
				ui.Spacer()
				if t.Role == "reviewer" {
					s.reviewerModelPill(p, t, fallbackModel)
					return
				}
				s.sessionModelPicker(p, t, false)
			})
		})
	})
}

func (s *desktop) reviewerModelPill(p palette, t domain.Thread, fallbackModel string) {
	shown := displayModelName(s, t.Runtime, t.Model, fallbackModel)
	ui.Row().Style(style.Height(26), style.Padding(0, 9, 0, 5), style.Gap(6), style.Radius(13), style.Align(style.Center), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.Border), style.NoShrink(true)).Children(func() {
		agentTileBadge(t.Runtime, p.Dark, 16, false)
		ui.Text(shown).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(p.TextMuted), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(164))
	})
}

func (s *desktop) sessionModelPickerOpts(t domain.Thread, running bool) composerPickerOpts {
	rx := s.rxInit()
	_ = rx.settingsRev.Get()
	_ = rx.language.Get()
	fallbackModel := s.runtimeSettings.ConfigFor(t.Runtime).Model
	connected := rx.connected.Get()
	reason := ""
	if !connected {
		reason = s.tr("Backend disconnected · Reconnect to switch agent / model")
	} else if running {
		reason = s.tr("Running · Finish current turn to switch agent / model / level")
	}
	return composerPickerOpts{
		Key:            "composer-model-" + t.ID,
		AllowSwitchRT:  t.TaskID == "",
		ReadOnly:       t.TaskID != "",
		Disabled:       t.TaskID == "" && (!connected || running),
		DisabledReason: reason,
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
			s.updateThreadConfig(t.ID, nil, nil, &next, nil, nil)
		},
		OnSelectSpeed: func(next domain.ServiceTier) {
			s.updateThreadConfig(t.ID, nil, nil, nil, nil, &next)
		},
		OnSelectOrchestrator: func(next *domain.OrchestratorConfig) {
			s.setThreadOrchestrator(t.ID, next)
		},
		OnSelectMode: func(next domain.PermissionMode) {
			s.setThreadMode(t.ID, next)
		},
	}
}

func (s *desktop) sessionModelPicker(p palette, t domain.Thread, running bool) {
	s.composerModelPopover(p, s.sessionModelPickerOpts(t, running))
}

func (s *desktop) sessionModelPickerReactive(thread func() domain.Thread, running func() bool) {
	s.composerModelPopoverReactive(func() composerPickerOpts {
		return s.sessionModelPickerOpts(thread(), running())
	})
}

func (s *desktop) sessionComposer(thread func() domain.Thread, v *sessionView) {
	c := ui.Current()
	rx, vrx := s.rxInit(), v.rxInit()
	id := ui.Untrack(thread).ID
	draftSig := vrx.draft
	draftBuffer := ui.NewTextBuffer(v.draft)
	initialDraft := true
	ui.Watch(draftSig.Get, func(text, _ string) {
		if initialDraft {
			initialDraft = false
			// Drafts restored before the composer mounts also seed its signal.
			if text != v.draft {
				draftSig.Set(v.draft)
				return
			}
		}
		if draftBuffer.String() != text {
			draftBuffer.Set(text)
		}
	})
	activeRun := ui.NewMemoFunc(func() domain.Run {
		_ = rx.runsRev.Get()
		run, _ := s.active(id)
		return run
	}, sameTimelineRun)
	running := func() bool { return activeRun.Get().ID != "" }
	canSteer := func() bool {
		run := activeRun.Get()
		return run.State == domain.Running && run.Kind == "agent" && domain.RuntimeSupportsSteer(thread().Runtime)
	}
	hasStructuredDraft := func() bool {
		return len(vrx.attachments.Get())+len(vrx.skills.Get())+len(vrx.delegations.Get()) > 0
	}
	prompt := ui.NewMemo(func() string { return formatAnnotationsForPrompt(vrx.annotations.Get(), draftSig.Get()) })
	hasDraft := func() bool { return strings.TrimSpace(prompt.Get()) != "" || hasStructuredDraft() }
	sendDisabled := func() bool {
		return rx.settings.Get() || !rx.connected.Get() || vrx.sending.Get() || !hasDraft() || len(prompt.Get()) > app.MaxInput
	}
	ui.Watch(rx.speedPopOpen.Get, func(open, _ bool) {
		if open {
			s.setSpeedPopOpen(false)
			s.setEffortPopOpen(false)
			s.setModelPopOpen(true)
		}
	})

	ui.Column().Style(style.Padding(4, 22, 18, 22), style.NoShrink(true)).PassThrough(true).Children(func() {
		chatLanePassThrough(func() {
			radius := func() float32 { return floatingDockRadius(s.pal()) }
			// The shadow stays still while messages move behind the live glass.
			shadowLayer := ui.Box().Style(
				style.Position(style.Absolute), style.Top(0), style.Left(0),
				style.Width(style.Fill), style.Height(style.Fill), style.Radius(radius),
				s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
			).IgnoreInput(true).Cache()
			card := ui.Column().Key("composer-card-"+id).Style(
				style.Width(style.Fill), style.MinHeight(115), style.Radius(radius), style.Overflow(style.Clip),
				s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
			)
			cardSize := card.Size()
			contentPadding := style.Dynamic(func() style.Attr {
				horizontal := float32(15)
				if w := cardSize.Get().Width; w > 0 && w < 680 {
					horizontal = 11
				}
				return style.Padding(13, horizontal, 11, horizontal)
			})
			dragOver := s.handleComposerDrop(card, &v.attachments)
			focused := card.FocusWithin
			card.MaterialFunc(func() ui.Material {
				p := s.pal()
				return liquidDockMaterial(p, floatingDockGlassTint(p, focused()), p.PanelOpaque, 0.46, false)
			})
			paintComposerChrome(card, shadowLayer, s.pal, focused, dragOver, radius, true)

			slashTarget := func(t domain.Thread) slashMenuTarget {
				tgt := slashMenuTarget{
					keyPrefix: "sess-" + id, threadID: id, runtimeID: t.Runtime, worktree: t.Worktree,
					draft: &v.draft, skills: &v.skills, menu: &v.slashMenu,
					onDraft: func() { s.changeDraft(id) },
				}
				tgt.onSend = func() {
					if !s.tryExecuteHostSlashCommand(tgt) {
						s.send(id)
					}
				}
				return tgt
			}
			delegationsChanged := func() {
				v.delegationsGen++
				s.changeDraft(id)
			}
			mentionTarget := func(t domain.Thread) agentMentionTarget {
				return agentMentionTarget{
					keyPrefix: "sess-" + id, runtimeID: t.Runtime, draft: &v.draft,
					delegations: &v.delegations, menu: &v.agentMentionMenu,
					onDraft: func() { s.changeDraft(id) }, onChange: delegationsChanged,
				}
			}

			card.Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(8), contentPadding).Children(func() {
					s.composerDropHint(dragOver)
					t := ui.Untrack(thread)
					p := s.palPeek()
					s.composerAnnotationsStrip(p, t, v)
					s.composerDelegationsStrip(p, "sess-"+id, &v.delegations, &v.agentMentionMenu, delegationsChanged)
					s.composerSkillsStrip(p, "sess-"+id, &v.skills)
					s.composerAttachmentsStrip(p, "sess-"+id, &v.attachments)

					var editor ui.Element
					captureRect := func() { v.composerInputRect = composerInputBounds(editor, card) }
					send := func() {
						if ui.Untrack(sendDisabled) {
							return
						}
						captureRect()
						slashTarget(ui.Untrack(thread)).onSend()
					}
					placeholder := func() string {
						if canSteer() {
							return s.trSig("Type a message to queue or steer…")()
						}
						if running() {
							return s.trSig("Type a message to queue…")()
						}
						return s.trSig("Ask anything…")()
					}
					input := ui.TextAreaBufferBase(draftBuffer).Lines(2, 7).Placeholder(placeholder).ReadOnly(rx.settings).
						OnChange(func() {
							v.setDraft(draftBuffer.String())
							s.changeDraft(id)
						}).
						OnPaste(func(text string) bool { return s.handleComposerPaste(&v.attachments, text) }).
						OnTextKey(func(key ui.TextKey) bool {
							if rx.settings.Peek() {
								return key.Key == ui.KeyEnter
							}
							switch key.Key {
							case ui.KeyEscape, ui.KeyDown, ui.KeyUp, ui.KeyTab, ui.KeyEnter:
							default:
								return false
							}
							t := ui.Untrack(thread)
							if s.handleComposerCompletionKey(key, mentionTarget(t), slashTarget(t)) {
								return true
							}
							if key.Key != ui.KeyEnter || !rx.connected.Peek() || vrx.sending.Peek() {
								return false
							}
							if key.Mods == ui.Alt && ui.Untrack(canSteer) {
								if validSteerDraft(t.Runtime, v) {
									captureRect()
									v.setDraft(strings.TrimSpace(v.draft))
									v.editingDraft = true
									s.steer(id, activeRun.Peek().ID)
								}
								return true
							}
							if key.Mods != 0 && key.Mods != ui.Cmd {
								return false
							}
							if !ui.Untrack(sendDisabled) {
								v.setDraft(strings.TrimSpace(v.draft))
								v.editingDraft = true
								send()
							}
							return true
						})
					editor = glassEditMenu(input.Element, s.pal).FocusRing(false).Style(s.composerEditorStyle()).Label(s.trSig("Message"))
					ui.Watch(editor.Size().Get, func(_, _ ui.Size) { captureRect() })
					ui.Watch(func() [3]uint64 {
						_ = vrx.annotations.Get()
						return [3]uint64{v.slashMenu.revSig().Get(), v.agentMentionMenu.revSig().Get(), v.annotationsGen}
					}, func(_, _ [3]uint64) {
						if v.slashMenu.refocusInput || v.agentMentionMenu.refocusInput || v.annotationsFocusComposer {
							v.slashMenu.refocusInput = false
							v.agentMentionMenu.refocusInput = false
							v.annotationsFocusComposer = false
							editor.Focus(ui.FocusOptions{PreventScroll: true})
						}
					})

					ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(4), style.Align(style.Center)).Children(func() {
						s.composerAttachmentButton(p, "composer-attach-"+id, 26, &v.attachments)
						ui.Dynamic(func() {
							t, p := thread(), s.pal()
							_ = rx.settingsRev.Get()
							_ = rx.language.Get()
							locked := !rx.connected.Get() || t.Role == "reviewer"
							s.composerSpeedToolbarBtn(p, "composer-speed-"+id, t.Runtime, t.Model, s.effectiveThreadSpeed(t), &s.composerSpeedMenuOpen, locked || running(), func(next domain.ServiceTier) {
								s.updateThreadConfig(id, nil, nil, nil, nil, &next)
							})
							s.composerPermToolbarBtn(p, "composer-perm-"+id, s.effectiveThreadMode(t), &s.composerPermMenuOpen, locked, func(next domain.PermissionMode) {
								s.setThreadMode(id, next)
							})
							if !p.Nebula {
								s.composerCommandToolbarButtons(p, slashTarget(t), 26)
							}
						})
						ui.Spacer()
						s.composerContextPill(t)
						ui.DynamicOn(func() bool { return thread().Role == "reviewer" }, func(isReviewer bool) {
							if isReviewer {
								ui.Dynamic(func() {
									t, p := thread(), s.pal()
									_ = rx.settingsRev.Get()
									_ = rx.language.Get()
									s.reviewerModelPill(p, t, s.runtimeSettings.ConfigFor(t.Runtime).Model)
								})
								return
							}
							s.sessionModelPickerReactive(thread, running)
						})

						canStop := func() bool {
							run := activeRun.Get()
							return run.ID != "" && run.State != domain.NeedsReconcile
						}
						actionSwapReady := false
						ui.Watch(func() [2]bool { return [2]bool{canStop(), hasDraft()} }, func(_, _ [2]bool) {
							actionSwapReady = true
						})
						actionEnterStyle := func() style.Attr {
							if !actionSwapReady || s.palPeek().InstantTransition {
								return style.Attr{}
							}
							if s.reduceMotionPeek() {
								return style.Of(
									style.Enter(style.Opacity(0)),
									ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 120 * time.Millisecond, Ease: ui.EaseOut, NonMotion: true}, Opacity: true}),
								)
							}
							return style.Of(
								style.Enter(style.Opacity(0), style.Scale(0.86)),
								ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 180 * time.Millisecond, Ease: traceSegmentEase}, Opacity: true, Pose: true}),
							)
						}
						ui.Show(func() bool { return canSteer() && hasDraft() }, func() {
							disabled := func() bool {
								return rx.settings.Get() || !rx.connected.Get() || vrx.sending.Get() ||
									!canSubmitSteer(thread().Runtime, prompt.Get(), hasStructuredDraft())
							}
							steer := settingsGlassButton(s.pal, "steer-run", s.trSig("Steer short"), kubai.CornerDownRight(), true, false, disabled, nil).
								Label(s.trSig("Steer now")).Style(style.Height(composerActionSize), style.Radius(composerActionSize/2))
							onSingleActivation(steer, func() {
								captureRect()
								s.steer(id, activeRun.Peek().ID)
							})
							overlay.Tooltip(steer, s.trSig("Inject as steering message into active turn"), overlay.TooltipProps{Hotkey: "alt+enter"})
						})
						ui.Show(canStop, func() {
							ui.DynamicOn(func() string { return activeRun.Get().ID }, func(runID string) {
								stopping := func() bool { return activeRun.Get().State == domain.Cancelling }
								s.composerStopButton(runID, stopping).Style(style.Padding(0), actionEnterStyle(), style.Dynamic(func() style.Attr {
									if hasDraft() {
										return style.Margin(0, 4)
									}
									return style.Margin(0)
								}))
							})
						})
						ui.Show(func() bool { return !canStop() || hasDraft() }, func() {
							label := func() string {
								if running() {
									return s.trSig("Queue message")()
								}
								return s.trSig("Send")()
							}
							ui.Box().Key("send-action-wrap").Style(style.NoShrink(true), actionEnterStyle()).Children(func() {
								s.composerSendButton("send-message", label, "enter", sendDisabled, vrx.sending.Get, send)
							})
						})
					})
				})
			})
			ui.Show(func() bool { return c.Size().Get().Width < atelierCompactShellThreshold }, func() {
				ui.Row().Style(style.Width(style.Fill), style.Padding(4, 2, 0, 2), style.Justify(style.End), style.Align(style.Center)).Children(func() {
					s.sessionTelemetryPill(false)
				})
			})
			ui.DynamicOn(func() [2]string {
				t := thread()
				return [2]string{t.Runtime, t.Worktree}
			}, func(_ [2]string) {
				t := ui.Untrack(thread)
				p := s.palPeek()
				s.composerAgentMentionMenu(p, card, mentionTarget(t))
				s.composerSlashMenu(p, card, slashTarget(t))
			})
		})
	})
}

func composerInputBounds(input, card ui.Element) ui.Rect {
	if r := input.LayoutBounds(); r.W > 4 && r.H > 4 {
		return r
	}
	return card.LayoutBounds()
}

func (s *desktop) composerEditorStyle() style.Attr {
	return style.Of(style.Width(style.Fill), style.Padding(2, 0), style.LineHeight(1.55),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(style.PlaceholderColor(p.TextSubtle), style.FontSize(p.ChatFontSize), style.TextColor(p.Text))
		}),
	)
}

func (s *desktop) composerDropHint(dragOver func() bool) {
	ui.Show(func() bool { return dragOver() && s.pal().Nebula }, func() {
		ui.Row().Style(style.Width(style.Fill), style.Padding(6, 10), style.Gap(7), style.Radius(8), style.Align(style.Center),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.Accent.Alpha(0.11)), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.45)), style.TextColor(p.Accent))
			}),
		).Children(func() {
			ui.Icon(kubai.Upload()).Style(style.FontSize(13), style.NoShrink(true))
			ui.Text(s.trSig("Drop to attach files (paste or drag supported)")).Style(style.FontSize(11.5), style.FontWeight(560), style.SingleLine(true))
		})
	})
}

func (s *desktop) composerSendButton(key string, label func() string, hotkey string, disabled, sending func() bool, send func()) {
	btn := ui.ButtonBase().Key(key).Label(label).Disabled(disabled).Style(
		style.Width(composerActionSize), style.Height(composerActionSize), style.Radius(composerActionSize/2),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
	)
	stylePrimaryActionButton(btn, s.pal, disabled, composerActionSize/2)
	btn.Children(func() {
		ui.Show(sending, func() {
			paintSpinningIcon(key+"-spin", kubai.LoaderCircle(), 15, 15, s.palColor(func(p palette) style.Color { return p.TextSubtle }), time.Second, s.reduceMotion)
		}, func() {
			ui.Icon(kubai.ArrowUp()).Style(style.FontSize(15))
		})
	})
	onSingleActivation(btn, send)
	overlay.Tooltip(btn, func() string {
		if !s.rxInit().connected.Get() {
			return s.trSig("Backend disconnected · Reconnecting…")()
		}
		return label()
	}, overlay.TooltipProps{Hotkey: hotkey})
}

func paintComposerChrome(card, shadowLayer ui.Element, pal func() palette, focused, dragOver func() bool, radius func() float32, hasInnerFill bool) {
	c := ui.Current()
	active := func() bool { return focused() && !dragOver() }
	focus := ui.NewAnimated(0, ui.Animation{Duration: 200 * time.Millisecond, NonMotion: true})
	sweep := ui.NewAnimated(0, ui.Animation{Duration: composerMarqueeSweepDuration, Ease: ui.Linear})
	type chromeState struct{ active, reduced bool }
	ui.Watch(func() chromeState {
		return chromeState{active(), c.Preferences().ReduceMotion || pal().ReduceMotion}
	}, func(state, _ chromeState) {
		focus.Set(boolToF32(state.active))
		if state.active && !state.reduced {
			sweep.Set(1)
		} else {
			sweep.Jump(boolToF32(state.active))
		}
	})
	type composerChrome struct {
		background, border style.Color
		borderWidth        float32
		shadow             style.BoxShadow
	}
	chrome := ui.NewMemo(func() composerChrome {
		p := pal()
		isFocused, isDragged := focused(), dragOver()
		k := focus.Get()
		bg, border, shadow := p.SurfaceRaised, p.Border, style.RGBA(9, 9, 11, 0.04)
		bd, y, blur := float32(1), float32(2), float32(10)
		fill := !hasInnerFill
		if !p.Nebula {
			if p.Dark {
				border, shadow = p.BorderStrong.Alpha(0.85), style.RGBA(0, 0, 0, 0.30)
			}
			if isDragged {
				border, shadow = p.Accent, p.Accent.Alpha(0.16)
			} else if k > 0.5 {
				border = style.Transparent
			}
		} else {
			bg, border, shadow = composerChromeBackground(p, isFocused), floatingDockGlassBorder(p), floatingDockGlassShadow(p)
			y, blur = 8, 26
			switch {
			case isDragged:
				fill, bd = true, 1.5
				switch {
				case p.Mono:
					bg, border = p.SurfaceRaised, p.Text.Alpha(0.42)
				case p.Spring:
					bg, border = p.AccentFill.Alpha(0.08), p.AccentFill.Alpha(0.60)
				default:
					bg, border = p.Accent.Alpha(0.07), p.Accent.Alpha(0.65)
				}
			case isFocused:
				border, y, blur = style.Transparent, 10, 30
				if p.Spring {
					alpha := float32(0.14)
					if p.Dark {
						alpha = 0.12
					}
					shadow = p.AccentFill.Alpha(alpha)
				} else if !p.Mono {
					shadow = p.PrimaryFill.Alpha(0.20)
				}
			default:
				border = border.Alpha(1 - k*0.75)
			}
		}
		if !fill {
			bg = style.Transparent
		}
		return composerChrome{
			background: bg, border: border, borderWidth: bd,
			shadow: style.BoxShadow{Y: y, Blur: blur, Color: shadow},
		}
	})
	card.Style(style.Dynamic(func() style.Attr {
		v := chrome.Get()
		return style.Of(style.Background(v.background), style.BorderWidth(v.borderWidth), style.BorderColor(v.border))
	}))
	shadowLayer.Style(style.Shadow(func() style.BoxShadow { return chrome.Get().shadow }))
	ui.Effect(func() {
		_ = pal()
		_ = radius()
		_ = focus.Get()
		_ = sweep.Get()
		_ = active()
		card.Repaint()
	})
	card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		if ui.Untrack(dragOver) {
			return
		}
		p := ui.Untrack(pal)
		k := focus.Peek()
		if p.Nebula && k < 0.99 {
			paintFloatingDockTopCatchlight(pt, r, p, 1-k)
		}
		if k > 0.005 {
			paintComposerFocusGlow(pt, r, ui.Untrack(radius), p, ui.Untrack(active), k, sweep.Peek())
		}
	})
}

func composerChromeBackground(p palette, focused bool) style.Color {
	var idle, focus style.Color
	switch {
	case p.Mono && p.Dark:
		idle, focus = style.RGBA(32, 35, 42, 0.72), style.RGBA(38, 41, 49, 0.84)
	case p.Mono:
		idle, focus = style.RGBA(255, 255, 255, 0.84), style.RGBA(255, 255, 255, 0.94)
	case p.Spring && p.Dark:
		idle, focus = style.RGBA(22, 30, 44, 0.74), style.RGBA(26, 35, 52, 0.86)
	case p.Spring:
		idle, focus = style.RGBA(248, 252, 250, 0.74), style.RGBA(253, 255, 254, 0.86)
	case p.Dark:
		idle, focus = style.RGBA(22, 17, 50, 0.74), style.RGBA(26, 20, 58, 0.86)
	default:
		idle, focus = style.RGBA(244, 243, 252, 0.74), style.RGBA(250, 249, 255, 0.86)
	}
	if focused {
		return focus
	}
	return idle
}

func (s *desktop) composerStopButton(runID string, stopping func() bool) ui.Element {
	btn := ui.ButtonBase().Key("stop-run-"+runID).Label(s.trSig("Stop generation")).Disabled(stopping).Style(
		style.Width(composerActionSize), style.Height(composerActionSize), style.Radius(composerActionSize/2),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(p.TransitionAttr, style.Cursor(style.CursorPointer),
				style.Background(settingsGlassControlBg(p, false).Mix(p.DangerSurface, 0.35)),
				style.BorderColor(settingsGlassCardBorder(p).Mix(p.Danger, 0.24)),
				style.Hover(style.Background(p.Danger.Alpha(0.16)), style.BorderColor(p.Danger.Alpha(0.45))),
				style.Pressed(style.Background(p.Danger.Alpha(0.24)), style.BorderColor(p.Danger.Alpha(0.55))),
				style.Disabled(style.Opacity(0.55), style.Cursor(style.CursorNotAllowed)),
			)
		}),
	)
	danger := s.palColor(func(p palette) style.Color { return p.Danger })
	btn.Children(func() {
		ui.Show(stopping, func() {
			paintSpinningIcon("stop-spin-"+runID, kubai.LoaderCircle(), 14, 14, danger, time.Second, s.reduceMotion)
		}, func() {
			ui.Box().Style(style.Width(9), style.Height(9), style.Radius(2), style.Background(danger))
		})
	})
	onSingleActivation(btn, func() { s.changeRun("run.cancel", runID) })
	overlay.Tooltip(btn, s.trSig("Stop generation (Esc)"), overlay.TooltipProps{})
	return btn
}

func stylePrimaryActionButton[P paletteValue, B ui.BoolValue](btn ui.Element, pal P, disabled B, rad float32) {
	hovered, pressed := ui.NewSignal(false), ui.NewSignal(false)
	btn.OnHover(hovered.Set).OnPress(pressed.Set).Style(
		style.BorderWidth(1), style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := readPalette(pal)
			if !p.Nebula {
				return style.Of(p.TransitionAttr, style.Background(p.Primary), style.BorderColor(style.Transparent), style.TextColor(p.PrimaryFg),
					style.Hover(style.Background(p.PrimaryHover)), style.Pressed(style.Background(p.PrimaryPressed)),
					style.Disabled(style.Background(p.SurfaceHover), style.BorderColor(p.BorderSubtle), style.TextColor(p.TextSubtle), style.Cursor(style.CursorNotAllowed)),
				)
			}
			offBg := style.RGBA(34, 26, 82, 0.08)
			if p.Dark {
				offBg = style.RGBA(255, 255, 255, 0.08)
			} else if p.Spring || p.Mono {
				offBg = style.RGBA(35, 41, 53, 0.08)
			}
			return style.Of(p.TransitionAttr, style.TextColor(style.Hex("#FFFFFF")), style.BorderColor(style.Transparent),
				style.Disabled(style.Background(offBg), style.TextColor(p.TextSubtle), style.Cursor(style.CursorNotAllowed)),
			)
		}),
	)
	ui.Effect(func() {
		_ = readPalette(pal)
		_ = readBool(disabled)
		_ = hovered.Get()
		_ = pressed.Get()
		btn.Repaint()
	})
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := ui.Untrack(func() palette { return readPalette(pal) })
		if !p.Nebula || ui.Untrack(func() bool { return readBool(disabled) }) {
			return
		}
		c0, c1 := p.SendGrad[0], p.SendGrad[1]
		if pressed.Peek() {
			c0 = c0.Mix(style.Hex("#000000"), 0.14)
			c1 = c1.Mix(style.Hex("#000000"), 0.14)
		} else if hovered.Peek() {
			c0 = c0.Mix(style.Hex("#FFFFFF"), 0.08)
			c1 = c1.Mix(style.Hex("#FFFFFF"), 0.08)
		}
		pt.Shadow(r, rad, 0, 4, 14, 0, p.PrimaryFill.Alpha(0.45))
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Oklab: true,
			Stops: []ui.GradientStop{{Color: c0, At: 0}, {Color: c1, At: 1}},
		}, rad)
		paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
			style.RGBA(255, 255, 255, 0.12), style.RGBA(255, 255, 255, 0.36))
	})
}

func (s *desktop) approval(p palette, a domain.Approval) {
	s.approvalCard(p, a)
}
