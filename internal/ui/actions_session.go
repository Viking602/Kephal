package ui

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"math"
	"slices"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/ui/kubai"
)

func (v *sessionView) scrollTimelineToEnd() {
	if v == nil {
		return
	}
	v.rxInit()
	v.listPinnedEnd = true
	if v.timelineScroll != nil {
		v.timelineScroll.ScrollTo(0, math.MaxFloat32)
	}
}

func (s *desktop) syncRunsSignals() {
	rx := s.rxInit()
	rx.runs.Set(s.snapshot.Runs)
	rx.runsRev.Set(s.runsRevision)
	bumpU64(rx.snapshotRev)
}

func (s *desktop) syncThreadsSignals() {
	rx := s.rxInit()
	rx.threads.Set(s.snapshot.Threads)
	bumpU64(rx.snapshotRev)
}

func (s *desktop) triggerContentReveal(dir float32) {
	s.contentRevealDir = dir
	s.contentRevealGen++
	if gen := s.contentRevealAnim.generation; gen != nil {
		gen.Set(s.contentRevealGen)
	}
}

func (s *desktop) triggerSessionSwitch(fromID, toID string) {
	var dir float32
	if fromID != "" && toID != "" && s.sidebarRowRects != nil {
		fromR, okFrom := s.sidebarRowRects[fromID]
		toR, okTo := s.sidebarRowRects[toID]
		if okFrom && okTo {
			switch {
			case toR.Y > fromR.Y+1:
				dir = 1
			case toR.Y < fromR.Y-1:
				dir = -1
			}
		}
	}
	s.sessionSwitchDir = dir
	s.bumpSessionSwitchGen()
}

func (s *desktop) selectThread(t domain.Thread) {
	s.selectThreadWithHistory(t, true)
}

func (s *desktop) selectThreadWithHistory(t domain.Thread, record bool) {
	rx := s.rxInit()
	wasNew := s.composingNew
	wasComposing := wasNew || s.workbench.mode != ""
	prevSelected := s.selected
	if t.ID != prevSelected {
		s.rememberSessionBrowser(prevSelected)
	}
	s.setCollapsed(t.ProjectID, false)
	s.setComposingNew(false)
	wbChanged := s.workbench.mode != "" || s.workbench.cliMode
	s.workbench.mode = ""
	rx.workbenchMode.Set("")
	s.workbench.cliMode = false
	rx.cliMode.Set(false)
	s.prefs.CLIMode = false
	if wbChanged {
		s.bumpWorkbench()
	}
	s.setSettingsOpen(false)
	s.setNarrowSidebarDrawerOpen(false)
	s.setContextPopOpen(false)
	s.setStatsPopOpen(false)
	if record && t.ID != "" {
		if s.navPos < 0 || s.navPos >= len(s.navHistory) || s.navHistory[s.navPos] != t.ID {
			if s.navPos >= 0 && s.navPos+1 < len(s.navHistory) {
				s.navHistory = s.navHistory[:s.navPos+1]
			}
			s.navHistory = append(s.navHistory, t.ID)
			if len(s.navHistory) > 32 {
				s.navHistory = s.navHistory[len(s.navHistory)-32:]
			}
			s.navPos = len(s.navHistory) - 1
		}
	}
	if t.ID == prevSelected {
		if wasComposing {
			if wasNew {
				s.restoreSessionBrowser(t.ID)
			}
			s.triggerSessionSwitch("", t.ID)
			if s.writes == nil || s.session(t.ID).timelineLoaded {
				s.triggerContentReveal(-1)
			}
		}
		s.persistLayout()
		return
	}
	view := s.session(t.ID)
	view.scrollTimelineToEnd()
	if wasComposing {
		s.triggerSessionSwitch("", t.ID)
	} else {
		s.triggerSessionSwitch(prevSelected, t.ID)
	}
	reveal := s.writes == nil || view.timelineLoaded
	if !reveal {
		// Wait to play content entrance animation until useSnapshot loads this thread's history.
		s.contentRevealAnim.seenGen = s.contentRevealGen
		s.contentRevealAnim.active = false
		view.loadingSince = time.Time{}
	}
	s.flushDraft(prevSelected)
	s.closeSessionSidePanels()
	s.setSelected(t.ID)
	if reveal {
		s.triggerContentReveal(s.sessionSwitchDir)
	}
	s.setProject(t.ProjectID)
	s.prefs.Thread = t.ID
	s.prefs.Project = t.ProjectID
	s.sidePanelThreadID = t.ID
	s.restoreSessionBrowser(t.ID)
	s.target.Store(t.ID)
	s.setNotice("")
	s.persistLayout()
	s.wake()
	s.refreshPanel()
}

func (s *desktop) canNavBack() bool {
	if s.workbench.mode == workbenchBoard || s.workbench.mode == workbenchDAG {
		return true
	}
	if s.workbench.cliMode && s.workbench.composingCLI && len(s.workbench.ternStatus.Tabs) > 0 {
		return true
	}
	return s.navPos > 0 && len(s.navHistory) > 1
}

func (s *desktop) canNavForward() bool {
	return s.navPos >= 0 && s.navPos+1 < len(s.navHistory)
}

func (s *desktop) navBack() {
	if s.workbench.mode == workbenchBoard || s.workbench.mode == workbenchDAG {
		s.setWorkbenchMode(s.activeBaseMode())
		return
	}
	if s.workbench.cliMode && s.workbench.composingCLI && len(s.workbench.ternStatus.Tabs) > 0 {
		s.workbench.composingCLI = false
		s.bumpWorkbench()
		return
	}
	if !s.canNavBack() {
		return
	}
	s.navPos--
	id := s.navHistory[s.navPos]
	for _, th := range s.snapshot.Threads {
		if th.ID == id {
			s.selectThreadWithHistory(th, false)
			return
		}
	}
}

func (s *desktop) navForward() {
	if !s.canNavForward() {
		return
	}
	s.navPos++
	id := s.navHistory[s.navPos]
	for _, th := range s.snapshot.Threads {
		if th.ID == id {
			s.selectThreadWithHistory(th, false)
			return
		}
	}
}

func (s *desktop) call(method string, args, result any, after func(error)) {
	s.callWithNotice(method, args, result, true, after)
}

func (s *desktop) callQuiet(method string, args, result any, after func(error)) {
	s.callWithNotice(method, args, result, false, after)
}

func methodCallTimeout(method string) time.Duration {
	switch method {
	case "project.clone", "extensions.plugin.install_pi", "extensions.plugin.update_pi":
		return 4 * time.Minute
	case "run.cancel", "run.reconcile", "approval.decide", "draft.save":
		return 15 * time.Second
	case "shutdown":
		return 10 * time.Second
	default:
		if strings.HasPrefix(method, "board.") || strings.HasPrefix(method, "judge.") ||
			strings.HasPrefix(method, "dag.") || strings.HasPrefix(method, "github.") ||
			method == "git.action" || method == "thread.archive" || method == "thread.unarchive" {
			return 60 * time.Second
		}
		return 45 * time.Second
	}
}

func isIndependentSlowMethod(method string) bool {
	switch method {
	case "project.clone", "project.import", "project.create", "project.remove",
		"settings.save", "runtime.install", "runtime.auth.login", "runtime.auth.logout",
		"providers.oauth.start", "providers.oauth.cancel", "providers.oauth.logout",
		"thread.archive", "thread.unarchive", "git.action", "git.checkout", "git.sync",
		"file.save", "task.accept", "task.delegate":
		return true
	}
	return strings.HasPrefix(method, "board.") ||
		strings.HasPrefix(method, "extensions.") ||
		strings.HasPrefix(method, "github.") ||
		strings.HasPrefix(method, "judge.") ||
		strings.HasPrefix(method, "dag.")
}

func (s *desktop) callWithNotice(method string, args, result any, reportNotice bool, after func(error)) {
	id := domain.ID()
	runRPC := func(parent context.Context) {
		if parent == nil {
			parent = context.Background()
		}
		callCtx, cancel := context.WithTimeout(parent, methodCallTimeout(method))
		defer cancel()
		t0 := time.Now()
		err := s.client.Call(callCtx, method, id, args, result)
		var remote *ipc.Error
		if err != nil && !errors.As(err, &remote) &&
			!errors.Is(err, context.DeadlineExceeded) && !errors.Is(err, context.Canceled) &&
			time.Since(t0) < 1500*time.Millisecond && callCtx.Err() == nil {
			err = s.client.Call(callCtx, method, id, args, result)
		}
		s.post(func() {
			if err != nil && reportNotice {
				s.pushErrorToast(err.Error())
			}
			if after != nil {
				after(err)
			}
			if method != "draft.save" {
				s.wake()
			}
		})
	}
	if s.ctx != nil && s.ctx.Err() != nil {
		if after != nil {
			after(s.ctx.Err())
		}
		return
	}
	// Keep terminal commands ordered while a slow shell operation is pending.
	if s.cliWrites != nil && strings.HasPrefix(method, "tern.") {
		select {
		case s.cliWrites <- runRPC:
		default:
			s.failPendingAction(after)
		}
		return
	}
	// Bound independent work so long RPCs leave the session queue and daemon
	// capacity available for sending, cancelling, and answering approvals.
	if s.slowRPCSlots != nil && isIndependentSlowMethod(method) {
		select {
		case s.slowRPCSlots <- struct{}{}:
			go func() {
				defer func() { <-s.slowRPCSlots }()
				runRPC(s.ctx)
			}()
		default:
			s.failPendingAction(after)
		}
		return
	}
	s.queueOrFail(runRPC, after)
}

func (s *desktop) changeDraft(id string) {
	v := s.session(id)
	v.editingDraft = true
	if s.draftTimer != nil {
		s.draftTimer.Stop()
	}
	s.draftTimer = time.AfterFunc(300*time.Millisecond, func() { s.post(func() { s.flushDraft(id) }) })
}

func cloneAgentMentionsUI(src []domain.AgentMention) []domain.AgentMention {
	if len(src) == 0 {
		return nil
	}
	out := make([]domain.AgentMention, len(src))
	for i, m := range src {
		if m.ReadOnly != nil {
			ro := *m.ReadOnly
			m.ReadOnly = &ro
		}
		out[i] = m
	}
	return out
}

func agentMentionsEqualUI(a, b []domain.AgentMention) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].ID != b[i].ID ||
			a[i].Agent != b[i].Agent ||
			!strings.EqualFold(strings.TrimSpace(a[i].Model), strings.TrimSpace(b[i].Model)) ||
			a[i].Effort != b[i].Effort ||
			!boolPtrEqual(a[i].ReadOnly, b[i].ReadOnly) {
			return false
		}
	}
	return true
}

func (s *desktop) flushDraft(id string) {
	v := s.sessions[id]
	if v == nil || !v.editingDraft || v.sending || (v.draft == v.savedDraft && agentMentionsEqualUI(v.delegations, v.savedDelegations)) {
		return
	}
	text := v.draft
	dels := cloneAgentMentionsUI(v.delegations)
	s.call("draft.save", app.TextParams{ThreadID: id, Text: text, Delegations: dels}, nil, func(err error) {
		if err == nil {
			v.savedDraft = text
			v.savedDelegations = cloneAgentMentionsUI(dels)
			v.editingDraft = v.draft != text || !agentMentionsEqualUI(v.delegations, dels)
		}
	})
}

func (s *desktop) send(id string) {
	s.sendDraft(id, "run.send", "")
}

func (s *desktop) steer(id, run string) {
	s.sendDraft(id, "run.steer", run)
}

// sendAsyncAskAnswer submits a formatted answer to a non-blocking Codex async question
// without touching or clearing the user's in-progress Composer draft: uses `run.steer`
// while the main turn is still running, or `run.send` if the turn has already completed.
func (s *desktop) sendAsyncAskAnswer(id, activeRunID string, hasActive bool, text string) {
	text = strings.TrimSpace(text)
	if id == "" || text == "" {
		return
	}
	v := s.session(id)
	s.setSettled(id, false)
	method := "run.send"
	if hasActive && activeRunID != "" {
		method = "run.steer"
	}
	if s.writes == nil {
		if method == "run.steer" {
			seq := int64(len(v.history) + 1)
			v.historyRevision++
			v.history = append(v.history, domain.Entry{
				Seq: seq, ID: activeRunID + "/steer-" + domain.ID()[:8], RunID: activeRunID,
				Kind: "steer", Text: text, Status: "acknowledged",
			})
			v.syncTimelineSignals(activeRunID)
		} else {
			newRun := domain.Run{
				ID: "run-q-" + domain.ID()[:8], ThreadID: id, Kind: "agent",
				State: domain.Queued, Input: text, CreatedAt: time.Now().UTC(),
			}
			s.snapshot.Runs = append([]domain.Run{newRun}, s.snapshot.Runs...)
			s.runsChanged()
			s.syncRunsSignals()
		}
		v.scrollTimelineToEnd()
		return
	}
	var input any = app.TextParams{ThreadID: id, Text: text}
	if method == "run.steer" {
		input = app.SteerParams{RunID: activeRunID, Text: text}
	}
	var sent domain.Run
	s.call(method, input, &sent, func(err error) {
		if err == nil && method == "run.send" && sent.ID != "" {
			seen := false
			for _, existing := range s.snapshot.Runs {
				if existing.ID == sent.ID {
					seen = true
					break
				}
			}
			if !seen {
				s.snapshot.Runs = append([]domain.Run{sent}, s.snapshot.Runs...)
				s.runsChanged()
				s.syncRunsSignals()
			}
			v.scrollTimelineToEnd()
		}
	})
}

func (s *desktop) sendDraft(id, method, run string) {
	v := s.session(id)
	rawDraft := v.draft
	text := strings.TrimSpace(rawDraft)
	var atts []domain.Attachment
	var skills []domain.SkillInvocation
	var delegations []domain.AgentMention
	var annotations []chatQuoteAnnotation
	if len(v.attachments) > 0 {
		atts = append([]domain.Attachment(nil), v.attachments...)
	}
	if len(v.skills) > 0 {
		skills = append([]domain.SkillInvocation(nil), v.skills...)
	}
	sentGen := v.delegationsGen
	if len(v.delegations) > 0 {
		delegations = cloneAgentMentionsUI(v.delegations)
	}
	sentAnnGen := v.annotationsGen
	if len(v.annotations) > 0 {
		annotations = append([]chatQuoteAnnotation(nil), v.annotations...)
	}
	if (text == "" && len(atts) == 0 && len(skills) == 0 && len(delegations) == 0 && len(annotations) == 0) || v.sending {
		return
	}
	sendText := text
	if len(annotations) > 0 {
		sendText = formatAnnotationsForPrompt(annotations, text)
	}
	s.setSettled(id, false)
	hasMedia := len(atts) > 0
	originRect := v.composerInputRect
	if s.writes == nil {
		// Headless/demo mode: simulate queue or mid-turn steer locally.
		if method == "run.steer" {
			seq := int64(len(v.history) + 1)
			v.historyRevision++
			v.history = append(v.history, domain.Entry{
				Seq: seq, ID: run + "/steer-" + domain.ID()[:8], RunID: run,
				Kind: "steer", Text: sendText, Skills: skills, Delegations: delegations, Attachments: atts, Status: "acknowledged",
			})
			v.syncTimelineSignals(run)
			v.markMessageSentWithTrajectory(messageLaunchOpts{
				runID:       run,
				isSteer:     true,
				steerText:   sendText,
				previewText: text,
				originRect:  originRect,
			})
		} else {
			newRun := domain.Run{
				ID: "run-q-" + domain.ID()[:8], ThreadID: id, Kind: "agent",
				State: domain.Queued, Input: sendText, CreatedAt: time.Now().UTC(),
				Attachments: atts, Skills: skills, Delegations: delegations,
			}
			s.snapshot.Runs = append([]domain.Run{newRun}, s.snapshot.Runs...)
			s.runsChanged()
			s.syncRunsSignals()
			v.markMessageSentWithTrajectory(messageLaunchOpts{
				runID:       newRun.ID,
				hasMedia:    hasMedia,
				previewText: sendText,
				attCount:    len(atts),
				skillCount:  len(skills),
				originRect:  originRect,
			})
		}
		v.setDraft("")
		v.savedDraft, v.editingDraft = "", false
		if len(v.attachments) > 0 {
			s.markComposerAttachmentsCleared("sess-"+id, true)
		}
		vrx := v.rxInit()
		v.attachments = nil
		vrx.attachments.Set(nil)
		v.skills = nil
		vrx.skills.Set(nil)
		v.delegations = nil
		vrx.delegations.Set(nil)
		v.savedDelegations = nil
		v.delegationsGen++
		v.annotations = nil
		vrx.annotations.Set(nil)
		v.annotationsPopOpen = false
		vrx.annotationsPopOpen.Set(false)
		v.activeAnnotationPinID = ""
		vrx.activeAnnotationPinID.Set("")
		v.annotationsGen++
		v.slashMenu.manualOpen = false
		v.slashMenu.dismissedDraft = ""
		v.agentMentionMenu.dismissedDraft = ""
		v.agentMentionMenu.closeChipPopovers("")
		bumpU64(vrx.slashMenuRev)
		bumpU64(vrx.mentionMenuRev)
		v.scrollTimelineToEnd()
		return
	}
	_, wasActive := s.active(id)
	expectImmediate := method == "run.send" && !wasActive && len(s.queuedAgentRuns(id)) == 0
	s.flushDraft(id)
	v.setSending(true)
	var input any = app.TextParams{ThreadID: id, Text: sendText, Attachments: atts, Skills: skills, Delegations: delegations}
	if method == "run.steer" {
		input = app.SteerParams{RunID: run, Text: sendText, Attachments: atts, Skills: skills, Delegations: delegations}
	}
	var sent domain.Run
	s.call(method, input, &sent, func(err error) {
		v.setSending(false)
		if err == nil {
			vrx := v.rxInit()
			v.savedDraft = ""
			if len(v.attachments) > 0 {
				s.markComposerAttachmentsCleared("sess-"+id, true)
			}
			v.attachments = nil
			vrx.attachments.Set(nil)
			v.skills = nil
			vrx.skills.Set(nil)
			if v.delegationsGen == sentGen {
				v.delegations = nil
				vrx.delegations.Set(nil)
				v.savedDelegations = nil
			}
			if v.annotationsGen == sentAnnGen {
				v.annotations = nil
				vrx.annotations.Set(nil)
				v.annotationsPopOpen = false
				vrx.annotationsPopOpen.Set(false)
				v.activeAnnotationPinID = ""
				vrx.activeAnnotationPinID.Set("")
			}
			v.slashMenu.manualOpen = false
			v.slashMenu.dismissedDraft = ""
			v.agentMentionMenu.dismissedDraft = ""
			v.agentMentionMenu.closeChipPopovers("")
			bumpU64(vrx.slashMenuRev)
			bumpU64(vrx.mentionMenuRev)
			if method == "run.send" {
				v.markMessageSentWithTrajectory(messageLaunchOpts{
					runID:           sent.ID,
					hasMedia:        hasMedia,
					expectImmediate: expectImmediate,
					previewText:     sendText,
					attCount:        len(atts),
					skillCount:      len(skills),
					originRect:      originRect,
				})
				// Seed the server-accepted run into snapshot immediately so the sent bubble
				// launches on the exact same frame the composer clears (zero 15-30ms blank gap
				// waiting for the watch stream round-trip).
				if sent.ID != "" {
					seen := false
					for _, existing := range s.snapshot.Runs {
						if existing.ID == sent.ID {
							seen = true
							break
						}
					}
					if !seen {
						if len(sent.Attachments) == 0 && len(atts) > 0 {
							sent.Attachments = atts
						}
						if len(sent.Skills) == 0 && len(skills) > 0 {
							sent.Skills = skills
						}
						if len(sent.Delegations) == 0 && len(delegations) > 0 {
							sent.Delegations = delegations
						}
						s.snapshot.Runs = append([]domain.Run{sent}, s.snapshot.Runs...)
						s.runsChanged()
						s.syncRunsSignals()
					}
				}
			} else if method == "run.steer" {
				v.markMessageSentWithTrajectory(messageLaunchOpts{
					runID:       run,
					isSteer:     true,
					steerText:   sendText,
					previewText: text,
					originRect:  originRect,
				})
			}
			if rawDraft == v.draft || strings.TrimSpace(v.draft) == text {
				v.setDraft("")
			}
			v.editingDraft = v.draft != "" || len(v.delegations) > 0
			v.scrollTimelineToEnd()
		}
		s.flushDraft(id)
	})
}

// queuedAgentRuns returns pending user messages for threadID in FIFO send order
// (oldest queued first, newest at the bottom — matching the conversation flow).
func (s *desktop) queuedAgentRuns(threadID string) []domain.Run {
	var out []domain.Run
	if s.indexRuns() {
		positions := s.threadRunPositions[threadID].queued
		for i := len(positions) - 1; i >= 0; i-- {
			out = append(out, s.snapshot.Runs[positions[i]])
		}
		return out
	}
	for i := len(s.snapshot.Runs) - 1; i >= 0; i-- {
		r := s.snapshot.Runs[i]
		if r.ThreadID == threadID && r.Kind == "agent" && r.TaskID == "" && r.State == domain.Queued {
			out = append(out, r)
		}
	}
	return out
}

func (s *desktop) startEditQueued(v *sessionView, r domain.Run) {
	v.setEditingQueue(r.ID, r.Input)
}

func (s *desktop) cancelEditQueued(v *sessionView) {
	v.setEditingQueue("", "")
}

func (s *desktop) saveEditQueued(v *sessionView) {
	runID := v.editingQueueID
	text := v.editingQueueDraft
	var hasPayload bool
	for i := range s.snapshot.Runs {
		if s.snapshot.Runs[i].ID == runID && s.snapshot.Runs[i].State == domain.Queued {
			r := s.snapshot.Runs[i]
			hasPayload = len(r.Delegations) > 0 || len(r.Attachments) > 0 || len(r.Skills) > 0
			break
		}
	}
	if runID == "" || (!hasPayload && strings.TrimSpace(text) == "") || len(text) > app.MaxInput {
		return
	}
	for i := range s.snapshot.Runs {
		if s.snapshot.Runs[i].ID == runID && s.snapshot.Runs[i].State == domain.Queued {
			s.snapshot.Runs[i].Input = text
			s.syncRunsSignals()
			break
		}
	}
	v.setEditingQueue("", "")
	if s.writes == nil {
		return
	}
	s.call("run.edit", app.EditRunParams{RunID: runID, Text: text}, nil, nil)
}

func (s *desktop) promoteQueued(t domain.Thread, r domain.Run, promotion app.PromoteRunParams) {
	v := s.session(t.ID)
	if v.editingQueueID == r.ID {
		s.cancelEditQueued(v)
	}
	if r.ID != "" {
		if v.promotedRunIDs == nil {
			v.promotedRunIDs = make(map[string]bool, 4)
		}
		v.promotedRunIDs[r.ID] = true
	}
	if s.writes == nil {
		if active, ok := s.active(t.ID); promotion.Mode == app.PromoteSteer && ok &&
			active.State == domain.Running && active.ID == promotion.ActiveRunID {
			for i := range s.snapshot.Runs {
				if s.snapshot.Runs[i].ID == r.ID {
					s.snapshot.Runs[i].State = domain.Cancelled
					s.runsChanged()
					s.syncRunsSignals()
					break
				}
			}
			seq := int64(len(v.history) + 1)
			v.historyRevision++
			v.history = append(v.history, domain.Entry{
				Seq: seq, ID: active.ID + "/steer-" + r.ID, RunID: active.ID,
				Kind: "steer", Text: r.Input, Skills: r.Skills, Delegations: r.Delegations, Attachments: r.Attachments, Status: "acknowledged",
			})
			v.syncTimelineSignals(active.ID)
			v.scrollTimelineToEnd()
			return
		}
		// Move to end of s.snapshot.Runs (oldest/first in FIFO order)
		idx := -1
		for i := range s.snapshot.Runs {
			if s.snapshot.Runs[i].ID == r.ID {
				idx = i
				break
			}
		}
		if idx >= 0 {
			item := s.snapshot.Runs[idx]
			s.snapshot.Runs = append(s.snapshot.Runs[:idx], s.snapshot.Runs[idx+1:]...)
			s.snapshot.Runs = append(s.snapshot.Runs, item)
			s.runsChanged()
			s.syncRunsSignals()
		}
		return
	}
	s.call("run.promote", promotion, nil, func(err error) {
		if err != nil {
			delete(v.promotedRunIDs, r.ID)
			s.syncRunsSignals()
		}
	})
}

func (s *desktop) cancelQueued(t domain.Thread, r domain.Run) {
	v := s.session(t.ID)
	if v.editingQueueID == r.ID {
		s.cancelEditQueued(v)
	}
	for i := range s.snapshot.Runs {
		if s.snapshot.Runs[i].ID == r.ID && s.snapshot.Runs[i].State == domain.Queued {
			s.snapshot.Runs[i].State = domain.Cancelled
			s.runsChanged()
			s.syncRunsSignals()
			break
		}
	}
	if s.writes == nil {
		return
	}
	s.call("run.cancel", app.RunParams{RunID: r.ID}, nil, nil)
}

func (s *desktop) openNewFor(projectID string) {
	if projectID != "" {
		s.setProject(projectID)
	}
	s.openNew()
}

func (s *desktop) openNew() {
	if s.workbench.cliMode {
		s.openNewCLISession()
		return
	}
	s.ensureSettingsInit()
	rx := s.rxInit()
	wasComposing := s.composingNew
	s.rememberSessionBrowser(s.selected)
	s.closeSessionSidePanels()
	s.setSettingsOpen(false)
	s.setNarrowSidebarDrawerOpen(false)
	wbChanged := s.workbench.mode != "" || s.workbench.cliMode
	s.workbench.mode = ""
	rx.workbenchMode.Set("")
	s.workbench.cliMode = false
	rx.cliMode.Set(false)
	if wbChanged {
		s.bumpWorkbench()
	}
	s.setComposingNew(true)
	if !wasComposing {
		s.triggerSessionSwitch(s.selected, "")
		s.triggerContentReveal(1)
	}
	s.newDraftFocus = true
	s.setNewModelPopOpen(false)
	s.setNewEffortPopOpen(false)
	s.quickSpeedMenuOpen = false
	rx.quickSpeedMenuOpen.Set(false)
	s.setNewProjectMenuOpen(false)
	s.setNarrowPage(1)

	if s.project == "" {
		if vis := s.sortedVisibleProjects(); len(vis) > 0 {
			s.setProject(vis[0].ID)
		} else if len(s.snapshot.Projects) > 0 {
			s.setProject(s.snapshot.Projects[0].ID)
		}
	}
	activeProj := s.projectFor(s.project)

	// Prefer project-specific default runtime/model/effort/speed when configured;
	// otherwise remember last-used available runtime + model.
	chosenRT := ""
	if activeProj.DefaultRuntime != "" && s.probes[activeProj.DefaultRuntime].Available {
		chosenRT = activeProj.DefaultRuntime
	}
	if chosenRT == "" && s.prefs.LastRuntime != "" && s.probes[s.prefs.LastRuntime].Available {
		chosenRT = s.prefs.LastRuntime
	}
	if chosenRT == "" {
		for _, name := range s.availableRuntimes() {
			chosenRT = name
			break
		}
	}
	if chosenRT == "" {
		chosenRT = "codex"
	}
	s.newRuntime = chosenRT
	rx.newRuntime.Set(chosenRT)
	cfg := s.runtimeSettings.ConfigFor(chosenRT)
	liveModels := s.runtimeModels(chosenRT)
	projMatchesRT := activeProj.DefaultRuntime == "" || activeProj.DefaultRuntime == chosenRT
	if projMatchesRT && activeProj.DefaultModel != "" {
		s.newModel = activeProj.DefaultModel
	} else if s.prefs.LastRuntime == chosenRT && s.prefs.LastModel != "" &&
		(len(liveModels) == 0 || s.hasLiveModel(chosenRT, s.prefs.LastModel)) {
		s.newModel = s.prefs.LastModel
	} else if cfg.Model != "" {
		s.newModel = cfg.Model
	} else if def, ok := s.defaultModelFor(chosenRT); ok {
		s.newModel = def.ID
	} else {
		s.newModel = ""
	}
	rx.newModel.Set(s.newModel)
	if len(liveModels) == 0 && !s.isProbingRuntime(chosenRT) {
		s.probe()
	}
	if projMatchesRT && activeProj.DefaultEffort != domain.EffortDefault {
		s.newEffort = activeProj.DefaultEffort
	} else {
		s.newEffort = cfg.Effort
	}
	rx.newEffort.Set(s.newEffort)
	s.newModelEfforts = make(map[string]domain.EffortLevel)
	effInitModel := s.effectiveModelID(chosenRT, s.newModel, cfg.Model)
	if k := domain.ModelEffortKey(chosenRT, effInitModel); k != "" {
		s.newModelEfforts[k] = s.resolvedEffort(chosenRT, effInitModel, s.newEffort)
	}
	s.newPermMode = domain.EffectiveMode("", cfg.Mode)
	rx.newPermMode.Set(s.newPermMode)
	s.setNewPermMenuOpen(false)
	s.newWorkspaceMode = activeProj.EffectiveWorkspaceMode()
	rx.newWorkspaceMode.Set(s.newWorkspaceMode)
	s.setNewWorkspaceMenuOpen(false)
	if domain.RuntimeSupportsSpeed(chosenRT) {
		if projMatchesRT && activeProj.DefaultServiceTier != domain.TierDefault {
			s.newServiceTier = domain.NormalizeServiceTier(activeProj.DefaultServiceTier)
		} else {
			// Preserve TierDefault ("") when Kephal settings leave speed blank so each
			// Codex model inherits its real probed default (including ~/.codex/config.toml).
			s.newServiceTier = domain.NormalizeServiceTier(cfg.ServiceTier)
		}
	} else {
		s.newServiceTier = domain.TierDefault
	}
	rx.newServiceTier.Set(s.newServiceTier)
	if chosenRT == "agy" {
		s.newOrchestrator = domain.NormalizeOrchestratorConfig(cfg.Orchestrator)
	} else {
		s.newOrchestrator = nil
	}
	s.newSlashMenu.manualOpen = false
	s.newSlashMenu.query = ""
	s.newSlashMenu.selected = 0
	s.newSlashMenu.lastFilterKey = ""
	s.reconcileSkillsForRuntime(&s.newSkills, s.newRuntime, activeProj.Path)
	rx.newSkills.Set(s.newSkills)
}

// resolveEffortOnModelSelect computes the target effort when switching to (rt, modelID)
// per Section 4.2 (R-30 / R-31 / R-32):
//   - No thinking levels -> EffortDefault (full-width "默认")
//   - ① Session × model memory (if supported by target model)
//   - ② Current effort (if concrete and supported by target model)
//   - ③ Model's DefaultEffort (explicit value if present, else EffortDefault)
func (s *desktop) resolveEffortOnModelSelect(memory map[string]domain.EffortLevel, rt, modelID string, current domain.EffortLevel) domain.EffortLevel {
	levels := s.pickerEffortsForModel(rt, modelID)
	if len(levels) == 0 {
		return domain.EffortDefault
	}
	if k := domain.ModelEffortKey(rt, modelID); k != "" && memory != nil {
		if mem, ok := memory[k]; ok {
			norm := domain.NormalizeEffortLevel(mem)
			if norm != domain.EffortDefault && slices.Contains(levels, norm) {
				return norm
			}
		}
	}
	if normCur := domain.NormalizeEffortLevel(current); normCur != domain.EffortDefault && slices.Contains(levels, normCur) {
		return normCur
	}
	if def := s.defaultEffortForModel(rt, modelID); def != domain.EffortDefault && slices.Contains(levels, def) {
		return def
	}
	return domain.EffortDefault
}

func (s *desktop) selectNewModel(rt, model string) {
	s.ensureSettingsInit()
	prevRT := s.newRuntime
	prevModel := s.effectiveModelID(prevRT, s.newModel, s.runtimeSettings.ConfigFor(prevRT).Model)
	prevResolvedEff := s.resolvedEffort(prevRT, prevModel, s.newEffort)
	if s.newModelEfforts == nil {
		s.newModelEfforts = make(map[string]domain.EffortLevel)
	}
	if pk := domain.ModelEffortKey(prevRT, prevModel); pk != "" {
		s.newModelEfforts[pk] = prevResolvedEff
	}

	rx := s.rxInit()
	s.newRuntime = rt
	rx.newRuntime.Set(rt)
	s.newModel = strings.TrimSpace(model)
	rx.newModel.Set(s.newModel)
	s.prefs.LastRuntime = rt
	s.prefs.LastModel = s.newModel
	if prevRT != rt {
		cfg := s.runtimeSettings.ConfigFor(rt)
		s.newPermMode = domain.EffectiveMode("", cfg.Mode)
		rx.newPermMode.Set(s.newPermMode)
		if domain.RuntimeSupportsSpeed(rt) {
			s.newServiceTier = domain.NormalizeServiceTier(cfg.ServiceTier)
		} else {
			s.newServiceTier = domain.TierDefault
		}
		if rt == "agy" {
			s.newOrchestrator = domain.NormalizeOrchestratorConfig(cfg.Orchestrator)
		} else {
			s.newOrchestrator = nil
		}
		s.newSlashMenu.selected = 0
		s.newSlashMenu.lastFilterKey = ""
		s.reconcileSkillsForRuntime(&s.newSkills, rt, s.projectFor(s.project).Path)
		rx.newSkills.Set(s.newSkills)
	}
	effTargetModel := s.effectiveModelID(rt, s.newModel, s.runtimeSettings.ConfigFor(rt).Model)
	nextEff := s.resolveEffortOnModelSelect(s.newModelEfforts, rt, effTargetModel, prevResolvedEff)
	s.newEffort = nextEff
	rx.newEffort.Set(nextEff)
	if nk := domain.ModelEffortKey(rt, effTargetModel); nk != "" {
		s.newModelEfforts[nk] = nextEff
	}
	if m, ok := s.findModel(rt, s.newModel); ok && domain.RuntimeSupportsSpeed(rt) {
		selected := s.newServiceTier
		if selected == domain.TierDefault {
			selected = s.runtimeSettings.ConfigFor(rt).ServiceTier
		}
		if !m.SupportsServiceTier(selected) {
			s.newServiceTier = s.defaultServiceTierForModel(rt, s.newModel)
		}
	}
	rx.newServiceTier.Set(s.newServiceTier)
	s.bumpPrefs()
}

func (s *desktop) openPalette() {
	s.setPaletteOpen(true)
	s.setPaletteQuery("")
	s.setPaletteIndex(0)
	s.requestPaletteFocus()
}

func (s *desktop) toggleBottomDrawer(t domain.Thread) {
	s.setShowChecks(!s.prefs.ShowChecks)
	if s.prefs.ShowChecks && t.ID != "" {
		s.ensureGitLogLoaded(t, true)
	}
}

func (s *desktop) openWorkspaceTab(page int) {
	if s.prefs.ShowWorkspace && s.page == page {
		s.setShowWorkspace(false)
		return
	}
	s.setShowWorkspace(true)
	s.openWorkspacePage(page)
}

// dispatchPromptToSession sends a structured prompt (e.g. PR CI fix, review feedback repair,
// merge conflict resolution, or GitHub Issue task) directly into the active Agent thread.
func (s *desktop) resolveWorkspaceSessionTarget(targetThreadID string) string {
	tid := targetThreadID
	if strings.HasPrefix(tid, "cli-proj:") {
		projID := strings.TrimPrefix(tid, "cli-proj:")
		tid = ""
		if cur, ok := s.current(); ok && (projID == "" || cur.ProjectID == projID) {
			tid = cur.ID
		} else {
			for _, th := range s.snapshot.Threads {
				if th.ProjectID == projID && !s.isSettled(th.ID) {
					tid = th.ID
					break
				}
			}
		}
	}
	if tid == "" {
		if cur, ok := s.current(); ok {
			tid = cur.ID
		}
	}
	return tid
}

func (s *desktop) hasActiveRunForWorkspaceTarget(targetThreadID string) bool {
	tid := s.resolveWorkspaceSessionTarget(targetThreadID)
	if tid == "" {
		return false
	}
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != tid {
			continue
		}
		switch r.State {
		case domain.Queued, domain.Dispatching, domain.Running:
			return true
		}
	}
	return false
}

func (s *desktop) dispatchPromptToSession(targetThreadID, text, toastMsg string) bool {
	return s.dispatchPromptToSessionWithDone(targetThreadID, text, toastMsg, nil)
}

func (s *desktop) dispatchPromptToSessionWithDone(targetThreadID, text, toastMsg string, onDone func(ok bool)) bool {
	text = strings.TrimSpace(text)
	if text == "" {
		if onDone != nil {
			onDone(false)
		}
		return false
	}
	tid := s.resolveWorkspaceSessionTarget(targetThreadID)
	if tid == "" {
		s.newDraft = text
		s.rxInit().newDraft.Set(text)
		s.setComposingNew(true)
		s.setWsExpanded(false)
		if toastMsg != "" {
			s.pushInfoToast(toastMsg)
		}
		if onDone != nil {
			onDone(true)
		}
		return true
	}

	s.setSettled(tid, false)
	s.setWsExpanded(false)
	v := s.session(tid)
	if s.writes == nil {
		newRun := domain.Run{
			ID:        "run-gh-" + domain.ID()[:8],
			ThreadID:  tid,
			Kind:      "agent",
			State:     domain.Queued,
			Input:     text,
			CreatedAt: time.Now().UTC(),
		}
		s.snapshot.Runs = append([]domain.Run{newRun}, s.snapshot.Runs...)
		s.runsChanged()
		s.syncRunsSignals()
		v.scrollTimelineToEnd()
		if toastMsg != "" {
			s.pushSaveToast(toastMsg)
		}
		if onDone != nil {
			onDone(true)
		}
		return true
	}

	var sent domain.Run
	s.call("run.send", app.TextParams{ThreadID: tid, Text: text}, &sent, func(err error) {
		if err != nil {
			s.pushErrorToast(err.Error())
			if onDone != nil {
				onDone(false)
			}
			return
		}
		if sent.ID != "" {
			seen := false
			for _, existing := range s.snapshot.Runs {
				if existing.ID == sent.ID {
					seen = true
					break
				}
			}
			if !seen {
				s.snapshot.Runs = append([]domain.Run{sent}, s.snapshot.Runs...)
				s.runsChanged()
				s.syncRunsSignals()
			}
		}
		v.scrollTimelineToEnd()
		if toastMsg != "" {
			s.pushSaveToast(toastMsg)
		}
		if onDone != nil {
			onDone(true)
		}
	})
	return true
}

func deriveSessionTitle(prompt, fallback string) string {
	for _, raw := range strings.Split(strings.ReplaceAll(prompt, "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(raw)
		line = strings.TrimLeft(line, "#-*•> ")
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		runes := []rune(line)
		if len(runes) > 36 {
			return string(runes[:36]) + "…"
		}
		return line
	}
	return fallback
}

func (s *desktop) sendNewSession() {
	text := strings.TrimSpace(s.newDraft)
	atts := append([]domain.Attachment(nil), s.newAttachments...)
	skills := append([]domain.SkillInvocation(nil), s.newSkills...)
	var delegations []domain.AgentMention
	if len(s.newDelegations) > 0 {
		delegations = make([]domain.AgentMention, len(s.newDelegations))
		for i, d := range s.newDelegations {
			if d.ReadOnly != nil {
				ro := *d.ReadOnly
				d.ReadOnly = &ro
			}
			delegations[i] = d
		}
	}
	if s.project == "" || (text == "" && len(atts) == 0 && len(skills) == 0 && len(delegations) == 0) || len(s.newDraft) > app.MaxInput || s.newSending {
		return
	}
	if len(s.availableRuntimes()) == 0 {
		s.pushWarningToast(s.tr("Detect an available CLI in Settings."))
		return
	}
	s.ensureSettingsInit()
	rt := s.newRuntime
	if rt == "" || !s.probes[rt].Available {
		avail := s.availableRuntimes()
		rt = avail[0]
	}
	cfg := s.runtimeSettings.ConfigFor(rt)
	proj := s.projectFor(s.project)
	titleFallback := proj.Name
	if text == "" && len(delegations) > 0 && len(skills) == 0 && len(atts) == 0 {
		titleFallback = "@" + delegations[0].Agent
	} else if text == "" && len(skills) > 0 {
		titleFallback = "$" + skills[0].Name
	} else if text == "" && len(atts) > 0 {
		titleFallback = s.tr("Attachment message")
	}
	title := deriveSessionTitle(text, titleFallback)
	rawText := text
	originRect := s.newComposerInputRect

	rx := s.rxInit()
	s.prefs.LastRuntime = rt
	s.prefs.LastModel = strings.TrimSpace(s.newModel)
	s.setNewModelPopOpen(false)
	s.setNewEffortPopOpen(false)
	s.quickSpeedMenuOpen = false
	rx.quickSpeedMenuOpen.Set(false)
	s.setNewSpeedPopOpen(false)
	s.setNewProjectMenuOpen(false)
	s.setNewWorkspaceMenuOpen(false)
	s.newSlashMenu.manualOpen = false
	s.newSlashMenu.dismissedDraft = ""
	s.newAgentMentionMenu.dismissedDraft = ""

	effMode := domain.EffectiveMode(s.newPermMode, cfg.Mode)
	var tier domain.ServiceTier
	if domain.RuntimeSupportsSpeed(rt) {
		model := s.effectiveModelID(rt, s.newModel, cfg.Model)
		tier = s.resolvedServiceTier(rt, model, s.newServiceTier)
	}

	var orchCfg *domain.OrchestratorConfig
	if rt == "agy" {
		orchCfg = domain.EffectiveOrchestratorConfig(s.newOrchestrator, cfg.Orchestrator)
	}

	wsMode := domain.WorkspaceLocal
	if proj.HasGitBaseline() {
		if s.newWorkspaceMode != "" {
			wsMode = domain.NormalizeWorkspaceMode(s.newWorkspaceMode)
		} else {
			wsMode = proj.EffectiveWorkspaceMode()
		}
	}

	if s.writes == nil {
		// Headless/demo mode: create thread locally so UI tests can exercise the full flow.
		memCopy := maps.Clone(s.newModelEfforts)
		effM := s.effectiveModelID(rt, s.newModel, cfg.Model)
		if k := domain.ModelEffortKey(rt, effM); k != "" {
			if memCopy == nil {
				memCopy = make(map[string]domain.EffortLevel)
			}
			memCopy[k] = domain.NormalizeEffortLevel(s.newEffort)
		}
		createdID := "thr-" + domain.ID()[:8]
		createdWT := proj.Path
		createdBranch := proj.Branch
		var createdWS domain.WorkspaceMode
		if proj.HasGitBaseline() && wsMode == domain.WorkspaceWorktree {
			createdWS = domain.WorkspaceWorktree
			createdBranch = "kephal/" + createdID
		}
		created := domain.Thread{
			ID:             createdID,
			ProjectID:      s.project,
			Title:          title,
			Runtime:        rt,
			Model:          strings.TrimSpace(s.newModel),
			Worktree:       createdWT,
			PermissionMode: effMode,
			Effort:         domain.NormalizeEffortLevel(s.newEffort),
			ModelEfforts:   memCopy,
			ServiceTier:    tier,
			Orchestrator:   orchCfg,
			Branch:         createdBranch,
			WorkspaceMode:  createdWS,
		}
		s.snapshot.Threads = append([]domain.Thread{created}, s.snapshot.Threads...)
		newRun := domain.Run{
			ID: "run-q-" + domain.ID()[:8], ThreadID: created.ID, Kind: "agent",
			State: domain.Queued, Input: rawText, CreatedAt: time.Now().UTC(),
			Attachments: atts, Skills: skills, Delegations: delegations,
		}
		s.snapshot.Runs = append([]domain.Run{newRun}, s.snapshot.Runs...)
		s.runsChanged()
		s.syncThreadsSignals()
		s.syncRunsSignals()
		s.session(created.ID).markMessageSentWithTrajectory(messageLaunchOpts{
			runID:           newRun.ID,
			hasMedia:        len(atts) > 0,
			expectImmediate: true,
			previewText:     rawText,
			attCount:        len(atts),
			skillCount:      len(skills),
			originRect:      originRect,
		})
		s.newDraft = ""
		rx.newDraft.Set("")
		s.newAttachments = nil
		rx.newAttachments.Set(nil)
		s.newSkills = nil
		rx.newSkills.Set(nil)
		s.newDelegations = nil
		rx.newDelegations.Set(nil)
		s.newAgentMentionMenu.closeChipPopovers("")
		s.setComposingNew(false)
		s.selectThread(created)
		return
	}

	s.newSending = true
	rx.newSending.Set(true)
	var t domain.Thread
	s.call("thread.create", app.CreateParams{
		ProjectID:      s.project,
		Title:          title,
		Model:          strings.TrimSpace(s.newModel),
		Runtime:        rt,
		PermissionMode: effMode,
		Effort:         domain.NormalizeEffortLevel(s.newEffort),
		ModelEfforts:   maps.Clone(s.newModelEfforts),
		ServiceTier:    tier,
		Orchestrator:   orchCfg,
		WorkspaceMode:  wsMode,
	}, &t, func(err error) {
		if err != nil {
			s.newSending = false
			rx.newSending.Set(false)
			return
		}
		s.newDraft = ""
		rx.newDraft.Set("")
		if len(s.newAttachments) > 0 {
			s.markComposerAttachmentsCleared("new", true)
		}
		s.newAttachments = nil
		rx.newAttachments.Set(nil)
		s.newSkills = nil
		rx.newSkills.Set(nil)
		s.newDelegations = nil
		rx.newDelegations.Set(nil)
		s.newAgentMentionMenu.closeChipPopovers("")
		s.setComposingNew(false)
		view := s.session(t.ID)
		view.timelineLoaded = true
		view.rxInit().timelineLoaded.Set(true)
		view.setSending(true)
		s.selectThread(t)
		if s.runtimeSettings.TitleGenerator.IsEnabled() && strings.TrimSpace(rawText) != "" {
			s.generateThreadTitle(t.ID, rawText, t.Title, false)
		}
		var sent domain.Run
		s.call("run.send", app.TextParams{ThreadID: t.ID, Text: rawText, Attachments: atts, Skills: skills, Delegations: delegations}, &sent, func(sendErr error) {
			s.newSending = false
			rx.newSending.Set(false)
			view := s.session(t.ID)
			view.setSending(false)
			if sendErr != nil {
				vrx := view.rxInit()
				if view.draft == "" {
					view.setDraft(rawText)
				}
				if len(view.attachments) == 0 && len(atts) > 0 {
					view.attachments = append([]domain.Attachment(nil), atts...)
					vrx.attachments.Set(view.attachments)
				}
				if len(view.skills) == 0 && len(skills) > 0 {
					view.skills = append([]domain.SkillInvocation(nil), skills...)
					vrx.skills.Set(view.skills)
				}
				if len(view.delegations) == 0 && len(delegations) > 0 {
					view.delegations = cloneAgentMentionsUI(delegations)
					vrx.delegations.Set(view.delegations)
					view.delegationsGen++
				}
				view.editingDraft = view.draft != "" || len(view.delegations) > 0
				return
			}
			view.markMessageSentWithTrajectory(messageLaunchOpts{
				runID:           sent.ID,
				hasMedia:        len(atts) > 0,
				expectImmediate: true,
				previewText:     rawText,
				attCount:        len(atts),
				skillCount:      len(skills),
				originRect:      originRect,
			})
			view.scrollTimelineToEnd()
		})
	})
}

func (s *desktop) setThreadMode(threadID string, mode domain.PermissionMode) {
	m := domain.NormalizePermissionMode(mode)
	s.updateThreadConfig(threadID, nil, nil, nil, &m, nil)
}

func (s *desktop) setThreadOrchestrator(threadID string, orch *domain.OrchestratorConfig) {
	if threadID == "" {
		return
	}
	clean := domain.NormalizeOrchestratorConfig(orch)
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			s.snapshot.Threads[i].Orchestrator = clean
			s.syncThreadsSignals()
			break
		}
	}
	if s.writes == nil {
		return
	}
	payload := clean
	if payload == nil {
		payload = &domain.OrchestratorConfig{}
	}
	s.call("thread.config", app.ThreadConfigParams{
		ThreadID:     threadID,
		Orchestrator: payload,
	}, nil, nil)
}

func (s *desktop) updateThreadConfig(threadID string, runtimeID *string, model *string, effort *domain.EffortLevel, mode *domain.PermissionMode, tier *domain.ServiceTier) {
	if threadID == "" {
		return
	}
	// Update local snapshot optimistically so switching agents, dragging sliders,
	// and picking models feels instantaneous.
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			previous := s.snapshot.Threads[i]
			prevEffModel := s.effectiveModelID(previous.Runtime, previous.Model, s.runtimeSettings.ConfigFor(previous.Runtime).Model)
			if pk := domain.ModelEffortKey(previous.Runtime, prevEffModel); pk != "" && previous.Effort != domain.EffortDefault {
				if s.snapshot.Threads[i].ModelEfforts == nil {
					s.snapshot.Threads[i].ModelEfforts = make(map[string]domain.EffortLevel)
				}
				if _, exists := s.snapshot.Threads[i].ModelEfforts[pk]; !exists {
					s.snapshot.Threads[i].ModelEfforts[pk] = domain.NormalizeEffortLevel(previous.Effort)
				}
			}
			if runtimeID != nil {
				nextRT := strings.ToLower(strings.TrimSpace(*runtimeID))
				if nextRT != "" && nextRT != s.snapshot.Threads[i].Runtime {
					prevRT := s.snapshot.Threads[i].Runtime
					if s.snapshot.Threads[i].RuntimeSessions == nil {
						s.snapshot.Threads[i].RuntimeSessions = make(map[string]string)
					}
					if s.snapshot.Threads[i].ProviderID != "" {
						s.snapshot.Threads[i].RuntimeSessions[prevRT] = s.snapshot.Threads[i].ProviderID
					}
					s.snapshot.Threads[i].Runtime = nextRT
					s.snapshot.Threads[i].ProviderID = s.snapshot.Threads[i].RuntimeSessions[nextRT]
					if model == nil {
						s.snapshot.Threads[i].Model = ""
					}
					if !domain.RuntimeSupportsSpeed(nextRT) && tier == nil {
						s.snapshot.Threads[i].ServiceTier = ""
					}
				}
			}
			if model != nil {
				s.snapshot.Threads[i].Model = strings.TrimSpace(*model)
			}
			if effort != nil {
				s.snapshot.Threads[i].Effort = domain.NormalizeEffortLevel(*effort)
			}
			if mode != nil {
				s.snapshot.Threads[i].PermissionMode = domain.NormalizePermissionMode(*mode)
			}
			if tier != nil {
				if domain.RuntimeSupportsSpeed(s.snapshot.Threads[i].Runtime) {
					s.snapshot.Threads[i].ServiceTier = domain.NormalizeServiceTier(*tier)
				} else {
					s.snapshot.Threads[i].ServiceTier = ""
				}
			}
			current := &s.snapshot.Threads[i]
			if effort != nil || model != nil || runtimeID != nil {
				effM := s.effectiveModelID(current.Runtime, current.Model, s.runtimeSettings.ConfigFor(current.Runtime).Model)
				if nk := domain.ModelEffortKey(current.Runtime, effM); nk != "" {
					if current.ModelEfforts == nil {
						current.ModelEfforts = make(map[string]domain.EffortLevel)
					}
					current.ModelEfforts[nk] = domain.NormalizeEffortLevel(current.Effort)
				}
			}
			if current.Runtime != previous.Runtime || !strings.EqualFold(current.Model, previous.Model) {
				current.ContextWindow = 0
				current.ContextWindowSeq = s.threadTimelineSeq(threadID)
			}
			if current.Runtime != previous.Runtime {
				if v := s.sessions[threadID]; v != nil {
					v.slashMenu.selected = 0
					v.slashMenu.lastFilterKey = ""
					s.reconcileSkillsForRuntime(&v.skills, current.Runtime, current.Worktree)
					v.rxInit().skills.Set(v.skills)
				}
			}
			s.syncThreadsSignals()
			break
		}
	}
	if s.writes == nil {
		return
	}
	s.call("thread.config", app.ThreadConfigParams{
		ThreadID:       threadID,
		Runtime:        runtimeID,
		Model:          model,
		Effort:         effort,
		PermissionMode: mode,
		ServiceTier:    tier,
	}, nil, nil)
}

func (s *desktop) threadTimelineSeq(id string) int64 {
	seq := s.snapshot.CutoffSeq
	if view := s.sessions[id]; view != nil {
		for _, entry := range view.history {
			seq = max(seq, entry.Seq)
		}
	}
	return seq
}

func (s *desktop) setThreadContextWindow(t domain.Thread, choice domain.ContextWindowSelection) {
	apply := func(updated domain.Thread) {
		for i := range s.snapshot.Threads {
			current := &s.snapshot.Threads[i]
			if current.ID == t.ID && current.Runtime == t.Runtime && current.Model == t.Model &&
				current.ContextWindowSeq <= updated.ContextWindowSeq {
				current.Model = updated.Model
				current.ContextWindow = updated.ContextWindow
				current.ContextWindowSeq = updated.ContextWindowSeq
				s.syncThreadsSignals()
				break
			}
		}
	}
	if s.writes == nil {
		updated := t
		updated.ContextWindow = choice.Tokens
		updated.ContextWindowSeq = s.threadTimelineSeq(t.ID)
		apply(updated)
		return
	}
	var updated domain.Thread
	s.call("thread.config", app.ThreadConfigParams{ThreadID: t.ID, ContextWindow: &choice}, &updated, func(err error) {
		if err == nil {
			apply(updated)
		}
	})
}

func (s *desktop) effectiveThreadMode(t domain.Thread) domain.PermissionMode {
	s.ensureSettingsInit()
	return domain.EffectiveMode(t.PermissionMode, s.runtimeSettings.ConfigFor(t.Runtime).Mode)
}

func (s *desktop) effectiveThreadModel(t domain.Thread) string {
	s.ensureSettingsInit()
	if m := strings.TrimSpace(t.Model); m != "" {
		return m
	}
	return strings.TrimSpace(s.runtimeSettings.ConfigFor(t.Runtime).Model)
}

func (s *desktop) effectiveThreadEffort(t domain.Thread) domain.EffortLevel {
	s.ensureSettingsInit()
	return domain.EffectiveEffort(t.Effort, s.runtimeSettings.ConfigFor(t.Runtime).Effort)
}

func (s *desktop) effectiveThreadSpeed(t domain.Thread) domain.ServiceTier {
	s.ensureSettingsInit()
	if !domain.RuntimeSupportsSpeed(t.Runtime) {
		return domain.TierDefault
	}
	if strings.TrimSpace(string(t.ServiceTier)) != "" {
		return domain.NormalizeServiceTier(t.ServiceTier)
	}
	return domain.NormalizeServiceTier(s.runtimeSettings.ConfigFor(t.Runtime).ServiceTier)
}

func (s *desktop) generateThreadTitle(threadID, prompt, expectedTitle string, force bool) {
	if threadID == "" {
		return
	}
	if s.titleGenInFlight == nil {
		s.titleGenInFlight = make(map[string]bool)
	}
	if s.titleGenInFlight[threadID] {
		return
	}
	if s.writes == nil || s.ctx == nil {
		return
	}
	s.titleGenInFlight[threadID] = true
	s.bumpTitleGen()
	params := app.GenerateTitleParams{
		ThreadID:      threadID,
		Prompt:        prompt,
		ExpectedTitle: expectedTitle,
		Force:         force,
	}
	go func() {
		var updated domain.Thread
		ctx, cancel := context.WithTimeout(s.ctx, 40*time.Second)
		err := s.client.Call(ctx, "thread.generate_title", "", params, &updated)
		cancel()
		s.post(func() {
			delete(s.titleGenInFlight, threadID)
			s.bumpTitleGen()
			if err != nil {
				if force {
					s.pushErrorToast(err.Error())
				}
				return
			}
			if updated.ID != "" && strings.TrimSpace(updated.Title) != "" {
				for i := range s.snapshot.Threads {
					if s.snapshot.Threads[i].ID == updated.ID {
						s.snapshot.Threads[i].Title = updated.Title
						s.syncThreadsSignals()
						break
					}
				}
			}
			s.wake()
		})
	}()
}

func (s *desktop) threadArchived(id string) bool {
	if id == "" {
		return false
	}
	for _, th := range s.snapshot.Threads {
		if th.ID == id {
			return th.Archived || th.StorageTier == domain.StorageTierArchived
		}
	}
	return false
}

func (s *desktop) canArchiveThread(id string) bool {
	if id == "" {
		return false
	}
	switch s.threadState(id) {
	case domain.Queued, domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
		return false
	}
	return true
}

func (s *desktop) isSettled(id string) bool {
	if !s.prefs.Settled[id] && !s.threadArchived(id) {
		return false
	}
	if !s.canArchiveThread(id) {
		return false
	}
	return true
}

func (s *desktop) archivedThreadCount() int {
	n := 0
	for _, th := range s.snapshot.Threads {
		if s.isSettled(th.ID) {
			n++
		}
	}
	return n
}

func (s *desktop) firstActiveThread(preferProjectID string) (domain.Thread, bool) {
	if preferProjectID != "" {
		for _, th := range s.snapshot.Threads {
			if th.ProjectID == preferProjectID && !s.isSettled(th.ID) {
				return th, true
			}
		}
	}
	for _, th := range s.snapshot.Threads {
		if !s.isSettled(th.ID) {
			return th, true
		}
	}
	return domain.Thread{}, false
}

func (s *desktop) setSettled(id string, settled bool) {
	if id == "" {
		return
	}
	wasArchived := s.threadArchived(id)
	if s.prefs.Settled == nil {
		s.prefs.Settled = make(map[string]bool)
	}
	if settled {
		s.prefs.Settled[id] = true
	} else {
		delete(s.prefs.Settled, id)
	}
	s.bumpPrefs()
	if !s.canArchiveThread(id) {
		return
	}
	// Optimistically update local snapshot metadata so UI reflects archive/unarchive immediately.
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID != id {
			continue
		}
		if settled {
			s.snapshot.Threads[i].Archived = true
			if s.snapshot.Threads[i].ArchivedAt.IsZero() {
				s.snapshot.Threads[i].ArchivedAt = time.Now().UTC()
			}
		} else {
			s.snapshot.Threads[i].Archived = false
			s.snapshot.Threads[i].ArchivedAt = time.Time{}
			if s.snapshot.Threads[i].StorageTier == domain.StorageTierArchived {
				s.snapshot.Threads[i].StorageTier = domain.StorageTierWarm
			}
		}
		break
	}
	s.syncThreadsSignals()
	s.bumpArchived()
	s.persistLayout()
	if s.writes == nil || strings.TrimSpace(s.client.DataDir) == "" {
		return
	}
	if settled && !wasArchived {
		s.callQuiet("thread.archive", app.ArchiveThreadParams{ThreadID: id}, nil, nil)
	} else if !settled && wasArchived {
		s.callQuiet("thread.unarchive", app.UnarchiveThreadParams{ThreadID: id}, nil, nil)
	}
}

func (s *desktop) confirmArchiveThread(t domain.Thread) {
	if t.ID == "" {
		return
	}
	if !s.canArchiveThread(t.ID) {
		s.pushWarningToast(s.tr("Running sessions cannot be archived. Stop the current run first."))
		return
	}
	title := strings.TrimSpace(t.Title)
	if title == "" {
		title = s.tr("Untitled")
	}
	detail := title
	if proj := s.projectFor(t.ProjectID); strings.TrimSpace(proj.Name) != "" {
		detail = strings.TrimSpace(proj.Name) + " · " + title
	}
	s.askPrimary(
		s.tr("Archive session"),
		s.tr("Archived sessions are hidden from the home sidebar and moved to Settings → Archived sessions, where you can view or unarchive them anytime."),
		detail,
		s.tr("Confirm archive"),
		kubai.Archive(),
		func() {
			s.archiveThread(t)
		},
	)
}

func (s *desktop) archiveThread(t domain.Thread) {
	if t.ID == "" || !s.canArchiveThread(t.ID) {
		return
	}
	s.setSettled(t.ID, true)
	if s.selected == t.ID {
		if next, ok := s.firstActiveThread(t.ProjectID); ok {
			s.selectThread(next)
		} else {
			s.closeSessionSidePanels()
			s.setSelected("")
			s.prefs.Thread = ""
			s.target.Store("")
		}
	}
	title := strings.TrimSpace(t.Title)
	if title == "" {
		title = s.tr("Untitled")
	}
	s.pushSaveToast(fmt.Sprintf(s.tr("Archived %q"), title))
}

func (s *desktop) unarchiveThread(t domain.Thread) {
	if t.ID == "" {
		return
	}
	s.setSettled(t.ID, false)
	title := strings.TrimSpace(t.Title)
	if title == "" {
		title = s.tr("Untitled")
	}
	s.pushSaveToast(fmt.Sprintf(s.tr("Unarchived %q"), title))
}
