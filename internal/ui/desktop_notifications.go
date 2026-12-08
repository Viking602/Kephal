package ui

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo"
	"kephal/internal/domain"
	"kephal/internal/platform"
)

type desktopNotifyKind string

const (
	desktopNotifyCompleted    desktopNotifyKind = "completed"
	desktopNotifyWaitingInput desktopNotifyKind = "waiting_input"
	desktopNotifyError        desktopNotifyKind = "error"
	desktopNotifyTest         desktopNotifyKind = "test"

	desktopNotifyIDPrefix     = "kephal-notify|"
	maxDesktopNotifySentKeys  = 512
	desktopNotifyPendingTTL   = 15 * time.Second
	desktopNotifySendTimeout  = 15 * time.Second
	desktopNotifyBodyMaxRunes = 110
	desktopNotifySubMaxRunes  = 64
)

// desktopNotification describes a single desktop notification to be delivered
// through the native OS notification center (or platform fallback).
type desktopNotification struct {
	ID       string
	Key      string
	Kind     desktopNotifyKind
	ThreadID string
	Title    string
	Subtitle string
	Body     string
	Urgency  string // "normal" | "critical"
	Silent   bool
}

type desktopNotifyState struct {
	seeded             bool
	seededAt           time.Time
	runStates          map[string]domain.State
	seenApprovals      map[string]bool
	seenAsyncAsks      map[string]bool
	seededAsyncThreads map[string]bool
	taskStates         map[string]domain.TaskState
	sentKeys           map[string]struct{}
	sentOrder          []string

	pendingMu       sync.Mutex
	pendingThreadID string
	pendingAt       time.Time

	osDenied        bool
	lastErr         string
	deliverOverride func(desktopNotification) error
	nowOverride     func() time.Time
}

var (
	notifyBearerRe = regexp.MustCompile(`(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}`)
	notifyTokenRe  = regexp.MustCompile(`\b(?:sk-[A-Za-z0-9_-]{8,}|sk_[A-Za-z0-9_-]{8,}|pk_[A-Za-z0-9_-]{8,}|oc_sk_[A-Za-z0-9_-]{8,}|gh[pous]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{12,}|glpat-[A-Za-z0-9_-]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{20,}|AKIA[0-9A-Z]{16})\b`)
	notifyKVSecRe  = regexp.MustCompile(`(?i)\b(api[_-]?key|access[_-]?token|auth[_-]?token|refresh[_-]?token|secret|password|authorization)\s*([:=])\s*("[^"]*"|'[^']*'|\S+)`)
)

func (st *desktopNotifyState) now() time.Time {
	if st != nil && st.nowOverride != nil {
		return st.nowOverride()
	}
	return time.Now()
}

func (st *desktopNotifyState) ensureMaps() {
	if st.runStates == nil {
		st.runStates = make(map[string]domain.State, 32)
	}
	if st.seenApprovals == nil {
		st.seenApprovals = make(map[string]bool, 16)
	}
	if st.seenAsyncAsks == nil {
		st.seenAsyncAsks = make(map[string]bool, 16)
	}
	if st.seededAsyncThreads == nil {
		st.seededAsyncThreads = make(map[string]bool, 16)
	}
	if st.taskStates == nil {
		st.taskStates = make(map[string]domain.TaskState, 16)
	}
	if st.sentKeys == nil {
		st.sentKeys = make(map[string]struct{}, 32)
	}
}

func (st *desktopNotifyState) markSent(key string) bool {
	if key == "" {
		return true
	}
	st.ensureMaps()
	if _, dup := st.sentKeys[key]; dup {
		return false
	}
	st.sentKeys[key] = struct{}{}
	st.sentOrder = append(st.sentOrder, key)
	if len(st.sentOrder) > maxDesktopNotifySentKeys {
		drop := st.sentOrder[0]
		st.sentOrder = st.sentOrder[1:]
		delete(st.sentKeys, drop)
	}
	return true
}

func (st *desktopNotifyState) setPendingThread(threadID string) {
	st.pendingMu.Lock()
	st.pendingThreadID = strings.TrimSpace(threadID)
	if st.pendingThreadID != "" {
		st.pendingAt = st.now()
	} else {
		st.pendingAt = time.Time{}
	}
	st.pendingMu.Unlock()
}

func (st *desktopNotifyState) peekPendingThread() (string, time.Time) {
	st.pendingMu.Lock()
	id, at := st.pendingThreadID, st.pendingAt
	st.pendingMu.Unlock()
	return id, at
}

func (st *desktopNotifyState) clearPendingThread(match string) {
	st.pendingMu.Lock()
	if match == "" || st.pendingThreadID == match {
		st.pendingThreadID = ""
		st.pendingAt = time.Time{}
	}
	st.pendingMu.Unlock()
}

func formatDesktopNotificationID(threadID string, kind desktopNotifyKind, eventID string) string {
	return desktopNotifyIDPrefix +
		url.PathEscape(strings.TrimSpace(threadID)) + "|" +
		url.PathEscape(string(kind)) + "|" +
		url.PathEscape(strings.TrimSpace(eventID))
}

func parseDesktopNotificationID(id string) (threadID string, ok bool) {
	if !strings.HasPrefix(id, desktopNotifyIDPrefix) {
		return "", false
	}
	rest := strings.TrimPrefix(id, desktopNotifyIDPrefix)
	parts := strings.SplitN(rest, "|", 3)
	if len(parts) < 2 {
		return "", false
	}
	tid, err := url.PathUnescape(parts[0])
	if err != nil {
		return "", false
	}
	return strings.TrimSpace(tid), true
}

func sanitizeNotificationText(raw string, maxRunes int) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	s = notifyBearerRe.ReplaceAllString(s, "Bearer [redacted]")
	s = notifyTokenRe.ReplaceAllString(s, "[redacted]")
	s = notifyKVSecRe.ReplaceAllString(s, "$1$2[redacted]")
	s = strings.Join(strings.Fields(s), " ")
	if maxRunes > 0 {
		s = truncateRunes(s, maxRunes)
	}
	return s
}

func allowsDesktopNotifyKind(cfg domain.NotificationConfig, kind desktopNotifyKind) bool {
	cfg = domain.NormalizeNotificationConfig(cfg)
	switch kind {
	case desktopNotifyTest:
		return true
	case desktopNotifyCompleted:
		return cfg.AllowsCompleted()
	case desktopNotifyWaitingInput:
		return cfg.AllowsWaitingInput()
	case desktopNotifyError:
		return cfg.AllowsError()
	default:
		return false
	}
}

func isPendingOrRunningRunState(st domain.State) bool {
	switch st {
	case domain.Queued, domain.Dispatching, domain.Running, domain.Cancelling:
		return true
	default:
		return false
	}
}

func isActiveTaskState(st domain.TaskState) bool {
	switch st {
	case domain.TaskQueued, domain.TaskImplementing, domain.TaskVerifying, domain.TaskReviewing:
		return true
	default:
		return false
	}
}

func isInternalNotificationThread(t domain.Thread) bool {
	if strings.TrimSpace(t.TaskID) != "" {
		return true
	}
	switch strings.TrimSpace(t.Role) {
	case "title", "subagent", "subagent-readonly", "reviewer", "planner":
		return true
	}
	return domain.IsDAGNodeRole(t.Role)
}

func isApprovalIgnoredThread(t domain.Thread) bool {
	if strings.TrimSpace(t.Role) == "title" {
		return true
	}
	return domain.IsDAGNodeRole(t.Role)
}

func isNotifiableRunKind(kind string) bool {
	switch strings.TrimSpace(kind) {
	case "", "agent", "review":
		return true
	default:
		return false
	}
}

func (s *desktop) notificationConfig() domain.NotificationConfig {
	return domain.NormalizeNotificationConfig(s.runtimeSettings.Notifications)
}

func (s *desktop) isWindowInForeground() bool {
	if s.windowHidden {
		return false
	}
	if s.win != nil && mygo.App.IsReady() {
		if !mygo.App.IsActive() || mygo.App.IsHidden() || s.win.IsMinimized() {
			return false
		}
		if s.windowStateInit && !s.windowFocused {
			return false
		}
		return true
	}
	return s.windowFocused
}

// isViewingThreadInForeground reports whether Kephal is actively focused in the
// foreground and the user is currently viewing threadID's conversation.
func (s *desktop) isViewingThreadInForeground(threadID string) bool {
	if threadID == "" || !s.isWindowInForeground() {
		return false
	}
	if s.settings || s.composingNew || s.workbench.mode != workbenchSessions || s.workbench.cliMode {
		return false
	}
	return s.selected == threadID
}

func (s *desktop) notificationThreadSubtitle(t domain.Thread) string {
	title := sanitizeNotificationText(t.Title, desktopNotifySubMaxRunes)
	if title == "" {
		title = s.tr("Untitled session")
	}
	proj := sanitizeNotificationText(s.projectFor(t.ProjectID).Name, 28)
	if proj != "" && !strings.EqualFold(proj, title) {
		return sanitizeNotificationText(proj+" · "+title, desktopNotifySubMaxRunes)
	}
	return title
}

func (s *desktop) notificationRunSnippet(threadID, runID, fallbackDetail string) string {
	if view := s.sessions[threadID]; view != nil {
		for i := len(view.history) - 1; i >= 0; i-- {
			e := view.history[i]
			if runID != "" && e.RunID != "" && e.RunID != runID {
				continue
			}
			if e.Kind == "assistant" {
				if text := sanitizeNotificationText(e.Text, desktopNotifyBodyMaxRunes); text != "" {
					return text
				}
			}
		}
	}
	return sanitizeNotificationText(fallbackDetail, desktopNotifyBodyMaxRunes)
}

func firstQuestionSnippet(questions []userInputQuestion) string {
	for _, q := range questions {
		txt := strings.TrimSpace(q.Question)
		if txt == "" {
			txt = strings.TrimSpace(q.Header)
		}
		if txt != "" {
			clean := sanitizeNotificationText(txt, desktopNotifyBodyMaxRunes)
			if len(questions) > 1 && clean != "" {
				return fmt.Sprintf("%s (+%d)", clean, len(questions)-1)
			}
			return clean
		}
	}
	return ""
}

func (s *desktop) approvalNotificationCopy(a domain.Approval) (title, body string) {
	if a.Method == "item/tool/requestUserInput" {
		title = s.tr("Agent needs your input")
		var parsed userInputSummaryBody
		if strings.TrimSpace(a.Summary) != "" && json.Unmarshal([]byte(a.Summary), &parsed) == nil {
			body = firstQuestionSnippet(parsed.Questions)
		}
		if body == "" {
			body = s.tr("Click to answer and continue the session.")
		}
		return title, body
	}
	title = s.tr("Agent awaiting approval")
	body = sanitizeNotificationText(a.Summary, desktopNotifyBodyMaxRunes)
	if body == "" {
		body = s.tr("Click to review and approve or decline.")
	}
	return title, body
}

func taskNotificationThreadID(task domain.Task, threadsByID map[string]domain.Thread) string {
	candidates := []string{task.SourceThreadID, task.TargetThreadID, task.WorkerThreadID, task.ReviewerThreadID}
	for _, id := range candidates {
		if id == "" {
			continue
		}
		if t, ok := threadsByID[id]; ok && !isInternalNotificationThread(t) {
			return id
		}
	}
	for _, id := range candidates {
		if id == "" {
			continue
		}
		if _, ok := threadsByID[id]; ok {
			return id
		}
	}
	return ""
}

func (s *desktop) processDesktopNotifications(snap domain.Snapshot) {
	st := &s.desktopNotify
	st.ensureMaps()

	threadsByID := make(map[string]domain.Thread, len(snap.Threads))
	for _, t := range snap.Threads {
		threadsByID[t.ID] = t
	}

	// Resolve any deferred click navigation (e.g. cold launch from notification click).
	s.consumePendingNotifiedThread()

	// Seed initial state silently so historical runs, tasks, and pending prompts
	// already present at startup never generate spurious notifications.
	if !st.seeded {
		st.seeded = true
		st.seededAt = st.now()
		for _, r := range snap.Runs {
			st.runStates[r.ID] = r.State
		}
		for _, a := range snap.Approvals {
			if a.Decision == "" {
				st.seenApprovals[a.ID] = true
			}
		}
		for _, task := range snap.Tasks {
			st.taskStates[task.ID] = task.State
		}
		for tid, view := range s.sessions {
			if view == nil || !view.timelineLoaded {
				continue
			}
			st.seededAsyncThreads[tid] = true
			for _, e := range pendingAsyncUserInputEntries(view) {
				st.seenAsyncAsks[tid+"/"+e.ID] = true
			}
		}
		return
	}

	// Track which threads currently have an active/queued run so queued follow-up
	// turns wait until the thread actually becomes idle before notifying completion,
	// and identify the latest run per thread for fast-run edge cases.
	threadHasActiveRun := make(map[string]bool, 8)
	latestRunByThread := make(map[string]string, len(snap.Threads))
	for _, r := range snap.Runs {
		if r.ThreadID != "" {
			if _, ok := latestRunByThread[r.ThreadID]; !ok {
				latestRunByThread[r.ThreadID] = r.ID
			}
			if isPendingOrRunningRunState(r.State) {
				threadHasActiveRun[r.ThreadID] = true
			}
		}
	}

	activeOrTransitionedThreads := make(map[string]bool, 8)
	for tid := range threadHasActiveRun {
		activeOrTransitionedThreads[tid] = true
	}

	var queue []desktopNotification
	cfg := s.notificationConfig()
	silent := !cfg.IsSoundEnabled()

	// 1. Agent / review run state transitions.
	for _, r := range snap.Runs {
		prev, seen := st.runStates[r.ID]
		st.runStates[r.ID] = r.State

		if r.TaskID != "" || !isNotifiableRunKind(r.Kind) {
			continue
		}
		t, ok := threadsByID[r.ThreadID]
		if !ok || isInternalNotificationThread(t) {
			continue
		}

		transitioned := seen && isPendingOrRunningRunState(prev) && prev != r.State
		if !transitioned && !seen && latestRunByThread[r.ThreadID] == r.ID {
			// Handle a brand-new run that started and reached a terminal state
			// between two snapshot refreshes without falsely notifying historical runs
			// loaded when switching threads.
			ts := r.FinishedAt
			if ts.IsZero() {
				ts = r.CreatedAt
			}
			if !ts.IsZero() && ts.After(st.seededAt.Add(-2*time.Second)) {
				transitioned = true
			}
		}
		if !transitioned {
			continue
		}
		activeOrTransitionedThreads[r.ThreadID] = true

		switch r.State {
		case domain.Completed:
			if threadHasActiveRun[r.ThreadID] {
				continue
			}
			body := s.notificationRunSnippet(r.ThreadID, r.ID, r.Detail)
			if body == "" {
				body = s.tr("Click to open the session and review the result.")
			}
			queue = append(queue, desktopNotification{
				ID:       formatDesktopNotificationID(r.ThreadID, desktopNotifyCompleted, r.ID),
				Key:      "run:" + r.ID + ":completed",
				Kind:     desktopNotifyCompleted,
				ThreadID: r.ThreadID,
				Title:    s.tr("Agent task completed"),
				Subtitle: s.notificationThreadSubtitle(t),
				Body:     body,
				Urgency:  "normal",
				Silent:   silent,
			})
		case domain.Failed, domain.NeedsReconcile:
			title := s.tr("Agent task failed")
			if r.State == domain.NeedsReconcile {
				title = s.tr("Agent task needs attention")
			}
			body := sanitizeNotificationText(r.Detail, desktopNotifyBodyMaxRunes)
			if body == "" {
				body = s.tr("Click to open the session and inspect the error.")
			}
			queue = append(queue, desktopNotification{
				ID:       formatDesktopNotificationID(r.ThreadID, desktopNotifyError, r.ID),
				Key:      "run:" + r.ID + ":" + string(r.State),
				Kind:     desktopNotifyError,
				ThreadID: r.ThreadID,
				Title:    title,
				Subtitle: s.notificationThreadSubtitle(t),
				Body:     body,
				Urgency:  "critical",
				Silent:   silent,
			})
		}
	}

	// 2. Pending approvals & blocking/non-blocking user input requests.
	liveApprovals := make(map[string]bool, len(snap.Approvals))
	for _, a := range snap.Approvals {
		if a.Decision != "" {
			continue
		}
		liveApprovals[a.ID] = true
		if st.seenApprovals[a.ID] {
			continue
		}
		st.seenApprovals[a.ID] = true

		t, ok := threadsByID[a.ThreadID]
		if !ok || isApprovalIgnoredThread(t) {
			continue
		}
		title, body := s.approvalNotificationCopy(a)
		queue = append(queue, desktopNotification{
			ID:       formatDesktopNotificationID(a.ThreadID, desktopNotifyWaitingInput, a.ID),
			Key:      "approval:" + a.ID,
			Kind:     desktopNotifyWaitingInput,
			ThreadID: a.ThreadID,
			Title:    title,
			Subtitle: s.notificationThreadSubtitle(t),
			Body:     body,
			Urgency:  "normal",
			Silent:   silent,
		})
	}
	for id := range st.seenApprovals {
		if !liveApprovals[id] {
			delete(st.seenApprovals, id)
		}
	}

	// 3. Non-blocking async_user_input entries on loaded timelines.
	for tid, view := range s.sessions {
		if view == nil || !view.timelineLoaded {
			continue
		}
		t, ok := threadsByID[tid]
		if !ok || isInternalNotificationThread(t) {
			continue
		}
		asks := pendingAsyncUserInputEntries(view)
		if !st.seededAsyncThreads[tid] {
			st.seededAsyncThreads[tid] = true
			// When opening a historical thread for the first time (with no active or
			// just-finished run), record existing unanswered questions silently.
			if !activeOrTransitionedThreads[tid] {
				for _, e := range asks {
					st.seenAsyncAsks[tid+"/"+e.ID] = true
				}
				continue
			}
		}
		for _, e := range asks {
			key := tid + "/" + e.ID
			if st.seenAsyncAsks[key] {
				continue
			}
			st.seenAsyncAsks[key] = true
			questions, _ := parseAsyncUserInputEvent(e)
			body := firstQuestionSnippet(questions)
			if body == "" {
				body = s.tr("Click to answer and continue the session.")
			}
			queue = append(queue, desktopNotification{
				ID:       formatDesktopNotificationID(tid, desktopNotifyWaitingInput, e.ID),
				Key:      "async:" + key,
				Kind:     desktopNotifyWaitingInput,
				ThreadID: tid,
				Title:    s.tr("Agent needs your input"),
				Subtitle: s.notificationThreadSubtitle(t),
				Body:     body,
				Urgency:  "normal",
				Silent:   silent,
			})
		}
	}

	// 4. Collaborative Task transitions (only for tasks previously observed active).
	for _, task := range snap.Tasks {
		prev, seen := st.taskStates[task.ID]
		st.taskStates[task.ID] = task.State
		if !seen || !isActiveTaskState(prev) || prev == task.State {
			continue
		}
		targetTID := taskNotificationThreadID(task, threadsByID)
		if targetTID == "" {
			continue
		}
		targetThread := threadsByID[targetTID]
		taskTitle := sanitizeNotificationText(task.Title, desktopNotifySubMaxRunes)
		subtitle := s.notificationThreadSubtitle(targetThread)
		if taskTitle != "" && !strings.EqualFold(taskTitle, targetThread.Title) {
			subtitle = sanitizeNotificationText(subtitle+" · "+taskTitle, desktopNotifySubMaxRunes)
		}

		switch task.State {
		case domain.TaskReady, domain.TaskAccepted:
			title := s.tr("Task ready for review")
			if task.State == domain.TaskAccepted {
				title = s.tr("Task completed")
			}
			body := sanitizeNotificationText(task.Detail, desktopNotifyBodyMaxRunes)
			if body == "" {
				body = s.tr("Click to open the session and review the task.")
			}
			queue = append(queue, desktopNotification{
				ID:       formatDesktopNotificationID(targetTID, desktopNotifyCompleted, task.ID),
				Key:      "task:" + task.ID + ":" + string(task.State),
				Kind:     desktopNotifyCompleted,
				ThreadID: targetTID,
				Title:    title,
				Subtitle: subtitle,
				Body:     body,
				Urgency:  "normal",
				Silent:   silent,
			})
		case domain.TaskBlocked, domain.TaskReconcile:
			title := s.tr("Task blocked")
			if task.State == domain.TaskReconcile {
				title = s.tr("Task needs attention")
			}
			body := sanitizeNotificationText(task.Detail, desktopNotifyBodyMaxRunes)
			if body == "" {
				body = s.tr("Click to open the session and inspect the issue.")
			}
			queue = append(queue, desktopNotification{
				ID:       formatDesktopNotificationID(targetTID, desktopNotifyError, task.ID),
				Key:      "task:" + task.ID + ":" + string(task.State),
				Kind:     desktopNotifyError,
				ThreadID: targetTID,
				Title:    title,
				Subtitle: subtitle,
				Body:     body,
				Urgency:  "critical",
				Silent:   silent,
			})
		}
	}

	for _, n := range queue {
		s.deliverDesktopNotification(n)
	}
}

func (s *desktop) deliverDesktopNotification(n desktopNotification) {
	cfg := s.notificationConfig()
	if !allowsDesktopNotifyKind(cfg, n.Kind) {
		return
	}
	if n.Kind != desktopNotifyTest && s.isViewingThreadInForeground(n.ThreadID) {
		return
	}
	if !s.desktopNotify.markSent(n.Key) {
		return
	}

	if s.desktopNotify.deliverOverride != nil {
		err := s.desktopNotify.deliverOverride(n)
		s.handleDesktopNotifyDeliveryOutcome(n, err)
		return
	}
	if s.win == nil || !mygo.App.IsReady() {
		// Headless tests (including dummy &mygo.Window{} without a running event loop)
		// should never send real OS notifications unless deliverOverride is installed.
		return
	}

	go s.deliverDesktopNotificationOS(n)
}

func (s *desktop) deliverDesktopNotificationOS(n desktopNotification) {
	base := s.ctx
	if base == nil {
		base = context.Background()
	}
	nctx, cancel := context.WithTimeout(base, desktopNotifySendTimeout)
	defer cancel()

	var err error
	if mygo.NotificationsSupported() {
		note := mygo.NewNotification(mygo.NotificationOptions{
			ID:       n.ID,
			Title:    n.Title,
			Subtitle: n.Subtitle,
			Body:     n.Body,
			Silent:   n.Silent,
			Group:    n.ThreadID,
		})
		err = note.ShowContext(nctx)
		if err == nil || errors.Is(err, mygo.ErrNotificationsDenied) || nctx.Err() != nil {
			s.postSafe(func() { s.handleDesktopNotifyDeliveryOutcome(n, err) })
			return
		}
	}

	// Fallback for unbundled local runs (e.g. `go run` on macOS) or unsupported native backends.
	body := n.Body
	if n.Subtitle != "" {
		if body != "" {
			body = n.Subtitle + " — " + body
		} else {
			body = n.Subtitle
		}
	}
	err = platform.SendDesktopNotification(nctx, platform.NotifySpec{
		AppName: "Kephal",
		Title:   n.Title,
		Body:    body,
		Urgency: n.Urgency,
	})
	s.postSafe(func() { s.handleDesktopNotifyDeliveryOutcome(n, err) })
}

func (s *desktop) handleDesktopNotifyDeliveryOutcome(n desktopNotification, err error) {
	denied := errors.Is(err, mygo.ErrNotificationsDenied)
	errMsg := ""
	if err != nil {
		errMsg = err.Error()
	}
	changed := false
	if err == nil && s.desktopNotify.osDenied {
		s.desktopNotify.osDenied = false
		changed = true
	} else if denied && !s.desktopNotify.osDenied {
		s.desktopNotify.osDenied = true
		changed = true
	}
	if s.desktopNotify.lastErr != errMsg {
		s.desktopNotify.lastErr = errMsg
		changed = true
	}
	if changed {
		s.bumpDesktopNotify()
	}

	if n.Kind == desktopNotifyTest {
		switch {
		case err == nil:
			s.pushInfoToast(s.tr("Test notification sent"))
		case denied:
			s.pushErrorToast(s.tr("System notifications are disabled for Kephal"))
		default:
			s.pushErrorToast(s.tr("Desktop notifications are unavailable in this environment"))
		}
	}
}

func (s *desktop) sendTestDesktopNotification() {
	cfg := s.notificationConfig()
	now := s.desktopNotify.now()
	n := desktopNotification{
		ID:       formatDesktopNotificationID("", desktopNotifyTest, fmt.Sprintf("test-%d", now.UnixNano())),
		Key:      "",
		Kind:     desktopNotifyTest,
		ThreadID: "",
		Title:    s.tr("Kephal notifications enabled"),
		Subtitle: s.tr("Desktop notifications"),
		Body:     s.tr("You will be notified here when Agent tasks finish, wait for input, or encounter errors."),
		Urgency:  "normal",
		Silent:   !cfg.IsSoundEnabled(),
	}
	s.deliverDesktopNotification(n)
}

func (s *desktop) handleDesktopNotificationClick(notifID string) {
	threadID, ok := parseDesktopNotificationID(notifID)
	if !ok {
		return
	}
	if threadID != "" {
		s.desktopNotify.setPendingThread(threadID)
	}
	// Headless tests without a live window event loop or post override execute directly.
	if (s.win == nil || !mygo.App.IsReady()) && s.postOverride == nil {
		s.focusNotifiedThread(threadID)
		return
	}
	s.postSafe(func() {
		s.focusNotifiedThread(threadID)
	})
}

func (s *desktop) bringDesktopWindowToFront() {
	if s.win == nil || !mygo.App.IsReady() || s.closing.Load() {
		return
	}
	mygo.App.Show()
	mygo.App.Focus()
	s.win.Restore()
	s.win.Show()
	s.win.Focus()
	platform.BringWindowToFront(s.win.NativeHandle())
}

func (s *desktop) focusNotifiedThread(threadID string) {
	s.bringDesktopWindowToFront()
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	if t, ok := s.thread(threadID); ok {
		s.desktopNotify.clearPendingThread(threadID)
		s.setPaletteOpen(false)
		s.selectThread(t)
		return
	}
	// Keep pending until the next snapshot hydrates the thread list (e.g. cold launch).
	s.desktopNotify.setPendingThread(threadID)
}

func (s *desktop) consumePendingNotifiedThread() {
	threadID, at := s.desktopNotify.peekPendingThread()
	if threadID == "" {
		return
	}
	if t, ok := s.thread(threadID); ok {
		s.desktopNotify.clearPendingThread(threadID)
		s.bringDesktopWindowToFront()
		s.setPaletteOpen(false)
		s.selectThread(t)
		return
	}
	if !at.IsZero() && s.desktopNotify.now().Sub(at) > desktopNotifyPendingTTL {
		s.desktopNotify.clearPendingThread(threadID)
	}
}
