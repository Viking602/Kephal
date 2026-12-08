package ui

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestDesktopNotificationIDRoundTripAndSanitization(t *testing.T) {
	id := formatDesktopNotificationID("thr/abc 123|x", desktopNotifyCompleted, "run-1")
	gotThread, ok := parseDesktopNotificationID(id)
	if !ok || gotThread != "thr/abc 123|x" {
		t.Fatalf("parseDesktopNotificationID(%q) = (%q, %v), want (%q, true)", id, gotThread, ok, "thr/abc 123|x")
	}

	testID := formatDesktopNotificationID("", desktopNotifyTest, "test-42")
	gotEmpty, ok := parseDesktopNotificationID(testID)
	if !ok || gotEmpty != "" {
		t.Fatalf("parseDesktopNotificationID(%q) = (%q, %v), want (\"\", true)", testID, gotEmpty, ok)
	}

	if _, ok := parseDesktopNotificationID("foreign-id"); ok {
		t.Fatal("expected foreign notification ID to be ignored")
	}

	raw := "Request failed:\nAuthorization: Bearer eyJhbGciOiJIUzI1NiJ9.secretpayload\nkey=sk-1234567890abcdef and oc_sk_9876543210abcdef api_key=supersecret123"
	clean := sanitizeNotificationText(raw, 200)
	for _, leaked := range []string{"eyJhbGci", "sk-1234567890abcdef", "oc_sk_9876543210abcdef", "supersecret123"} {
		if strings.Contains(clean, leaked) {
			t.Fatalf("expected secret %q to be redacted in %q", leaked, clean)
		}
	}
	if strings.Contains(clean, "\n") {
		t.Fatalf("expected newlines collapsed in %q", clean)
	}
}

func makeNotifyTestDesktop(t *testing.T) (*desktop, *[]desktopNotification) {
	t.Helper()
	s := demoDesktop()
	s.prefs.Language = "en"
	s.windowStateInit = true
	s.windowFocused = false
	s.windowHidden = false
	s.settings = false
	s.composingNew = false
	s.workbench.mode = workbenchSessions
	s.workbench.cliMode = false

	var delivered []desktopNotification
	s.desktopNotify.deliverOverride = func(n desktopNotification) error {
		delivered = append(delivered, n)
		return nil
	}
	return s, &delivered
}

func baseNotifySnapshot() domain.Snapshot {
	return domain.Snapshot{
		Projects: []domain.Project{
			{ID: "p1", Name: "Akivili", Path: "/repo/akivili"},
		},
		Threads: []domain.Thread{
			{ID: "t1", ProjectID: "p1", Title: "Fix notifications", Runtime: "codex"},
			{ID: "t2", ProjectID: "p1", Title: "Refactor proxy", Runtime: "claude"},
			{ID: "t-title", ProjectID: "p1", Title: "Title helper", Role: "title"},
			{ID: "t-sub", ProjectID: "p1", Title: "Subagent", Role: "subagent"},
			{ID: "t-dag", ProjectID: "p1", Title: "DAG node", Role: domain.RoleDAGNode},
		},
	}
}

func TestDesktopNotificationsRunTransitionsAndSuppression(t *testing.T) {
	s, delivered := makeNotifyTestDesktop(t)
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	s.desktopNotify.nowOverride = func() time.Time { return now }
	s.setSelected("t1")

	// 1. Initial seed must be completely silent, even with historical completed/failed runs.
	snap1 := baseNotifySnapshot()
	snap1.Runs = []domain.Run{
		{ID: "r-old-done", ThreadID: "t1", Kind: "agent", State: domain.Completed, FinishedAt: now.Add(-10 * time.Minute)},
		{ID: "r-old-fail", ThreadID: "t2", Kind: "agent", State: domain.Failed, Detail: "old error", FinishedAt: now.Add(-5 * time.Minute)},
		{ID: "r-live-1", ThreadID: "t1", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-1 * time.Minute)},
		{ID: "r-live-2", ThreadID: "t2", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-1 * time.Minute)},
		{ID: "r-live-title", ThreadID: "t-title", Kind: "agent", State: domain.Running},
		{ID: "r-live-sub", ThreadID: "t-sub", Kind: "agent", State: domain.Running},
		{ID: "r-live-dag", ThreadID: "t-dag", Kind: "agent", State: domain.Running},
	}
	s.useSnapshot("t1", snap1)
	if len(*delivered) != 0 {
		t.Fatalf("expected 0 notifications on initial seed, got %+v", *delivered)
	}

	// 2. Switching threads revealing older historical runs must NOT trigger notifications.
	snapHist := baseNotifySnapshot()
	snapHist.Runs = append([]domain.Run{}, snap1.Runs...)
	snapHist.Runs = append(snapHist.Runs, domain.Run{
		ID: "r-hist-older", ThreadID: "t2", Kind: "agent", State: domain.Failed, Detail: "yesterday", FinishedAt: now.Add(-24 * time.Hour),
	})
	s.useSnapshot("t1", snapHist)
	if len(*delivered) != 0 {
		t.Fatalf("expected 0 notifications for older historical run, got %+v", *delivered)
	}

	// 3. Background window: t1 completes with assistant message snippet; internal threads also finish (must be skipped).
	snap2 := baseNotifySnapshot()
	snap2.Timeline = []domain.Entry{
		{ID: "e-asst-1", RunID: "r-live-1", Kind: "assistant", Text: "Implemented native desktop notifications cleanly."},
	}
	snap2.Runs = []domain.Run{
		{ID: "r-live-1", ThreadID: "t1", Kind: "agent", State: domain.Completed, FinishedAt: now.Add(5 * time.Second)},
		{ID: "r-live-2", ThreadID: "t2", Kind: "agent", State: domain.Running},
		{ID: "r-live-title", ThreadID: "t-title", Kind: "agent", State: domain.Completed},
		{ID: "r-live-sub", ThreadID: "t-sub", Kind: "agent", State: domain.Completed},
		{ID: "r-live-dag", ThreadID: "t-dag", Kind: "agent", State: domain.Completed},
	}
	s.useSnapshot("t1", snap2)
	if len(*delivered) != 1 {
		t.Fatalf("expected exactly 1 completed notification, got %d: %+v", len(*delivered), *delivered)
	}
	n := (*delivered)[0]
	if n.Kind != desktopNotifyCompleted || n.ThreadID != "t1" {
		t.Fatalf("unexpected notification: %+v", n)
	}
	if !strings.Contains(n.Subtitle, "Akivili") || !strings.Contains(n.Subtitle, "Fix notifications") {
		t.Fatalf("expected project and session in subtitle, got %q", n.Subtitle)
	}
	if !strings.Contains(n.Body, "Implemented native desktop notifications") {
		t.Fatalf("expected assistant snippet in body, got %q", n.Body)
	}

	// Repeating the same snapshot must deduplicate.
	s.useSnapshot("t1", snap2)
	if len(*delivered) != 1 {
		t.Fatalf("expected duplicate snapshot to be deduplicated, got %d", len(*delivered))
	}

	// 4. Foreground viewing t1 -> t1 completion is SUPPRESSED, while t2 failure still NOTIFIES.
	s.windowFocused = true
	s.windowHidden = false
	snap3Start := baseNotifySnapshot()
	snap3Start.Runs = []domain.Run{
		{ID: "r-fg-1", ThreadID: "t1", Kind: "agent", State: domain.Running},
		{ID: "r-live-2", ThreadID: "t2", Kind: "agent", State: domain.Running},
	}
	s.useSnapshot("t1", snap3Start)

	snap3End := baseNotifySnapshot()
	snap3End.Runs = []domain.Run{
		{ID: "r-fg-1", ThreadID: "t1", Kind: "agent", State: domain.Completed},
		{ID: "r-live-2", ThreadID: "t2", Kind: "agent", State: domain.Failed, Detail: "HTTP 401 Bearer secret_token_123456"},
	}
	s.useSnapshot("t1", snap3End)
	if len(*delivered) != 2 {
		t.Fatalf("expected foreground t1 suppressed and background t2 failure delivered (total 2), got %d: %+v", len(*delivered), *delivered)
	}
	errNotif := (*delivered)[1]
	if errNotif.Kind != desktopNotifyError || errNotif.ThreadID != "t2" || errNotif.Urgency != "critical" {
		t.Fatalf("unexpected error notification: %+v", errNotif)
	}
	if strings.Contains(errNotif.Body, "secret_token_123456") {
		t.Fatalf("expected bearer token redacted in error body: %q", errNotif.Body)
	}

	// 5. Foreground window BUT user is inside Settings -> t1 completion MUST notify.
	s.settings = true
	snap4Start := baseNotifySnapshot()
	snap4Start.Runs = []domain.Run{
		{ID: "r-settings-1", ThreadID: "t1", Kind: "agent", State: domain.Running},
	}
	s.useSnapshot("t1", snap4Start)
	snap4End := baseNotifySnapshot()
	snap4End.Runs = []domain.Run{
		{ID: "r-settings-1", ThreadID: "t1", Kind: "agent", State: domain.Completed},
	}
	s.useSnapshot("t1", snap4End)
	if len(*delivered) != 3 {
		t.Fatalf("expected notification while viewing Settings (total 3), got %d", len(*delivered))
	}
	s.settings = false

	// 6. Queued follow-up run: completing run A while run B is queued waits until run B completes.
	s.windowFocused = false
	snapQ1 := baseNotifySnapshot()
	snapQ1.Runs = []domain.Run{
		{ID: "r-q-a", ThreadID: "t1", Kind: "agent", State: domain.Running},
		{ID: "r-q-b", ThreadID: "t1", Kind: "agent", State: domain.Queued},
	}
	s.useSnapshot("t1", snapQ1)

	snapQ2 := baseNotifySnapshot()
	snapQ2.Runs = []domain.Run{
		{ID: "r-q-a", ThreadID: "t1", Kind: "agent", State: domain.Completed},
		{ID: "r-q-b", ThreadID: "t1", Kind: "agent", State: domain.Running},
	}
	s.useSnapshot("t1", snapQ2)
	if len(*delivered) != 3 {
		t.Fatalf("expected completion deferred while follow-up run is still active, got %d", len(*delivered))
	}

	snapQ3 := baseNotifySnapshot()
	snapQ3.Runs = []domain.Run{
		{ID: "r-q-b", ThreadID: "t1", Kind: "agent", State: domain.Completed},
		{ID: "r-q-a", ThreadID: "t1", Kind: "agent", State: domain.Completed},
	}
	s.useSnapshot("t1", snapQ3)
	if len(*delivered) != 4 {
		t.Fatalf("expected notification once queue became idle (total 4), got %d", len(*delivered))
	}

	// 7. Intentional user interruption/cancellation must NOT notify.
	snapCancelStart := baseNotifySnapshot()
	snapCancelStart.Runs = []domain.Run{
		{ID: "r-int", ThreadID: "t1", Kind: "agent", State: domain.Running},
		{ID: "r-can", ThreadID: "t2", Kind: "agent", State: domain.Queued},
	}
	s.useSnapshot("t1", snapCancelStart)
	snapCancelEnd := baseNotifySnapshot()
	snapCancelEnd.Runs = []domain.Run{
		{ID: "r-int", ThreadID: "t1", Kind: "agent", State: domain.Interrupted},
		{ID: "r-can", ThreadID: "t2", Kind: "agent", State: domain.Cancelled},
	}
	s.useSnapshot("t1", snapCancelEnd)
	if len(*delivered) != 4 {
		t.Fatalf("expected 0 notifications for Interrupted/Cancelled runs, got %d", len(*delivered))
	}

	// 8. Brand-new fast run that starts and fails between polls after seededAt MUST notify.
	snapFast := baseNotifySnapshot()
	snapFast.Runs = []domain.Run{
		{ID: "r-fast-err", ThreadID: "t2", Kind: "agent", State: domain.Failed, Detail: "Provider unreachable", CreatedAt: now.Add(20 * time.Second), FinishedAt: now.Add(21 * time.Second)},
	}
	s.useSnapshot("t1", snapFast)
	if len(*delivered) != 5 || (*delivered)[4].Kind != desktopNotifyError || (*delivered)[4].ThreadID != "t2" {
		t.Fatalf("expected fast error run notification, got %+v", *delivered)
	}
}

func TestDesktopNotificationsWaitingForInputAndTasks(t *testing.T) {
	s, delivered := makeNotifyTestDesktop(t)
	s.setSelected("t1")

	// Seed with initial state (including one pre-existing approval that should NOT notify).
	snap1 := baseNotifySnapshot()
	snap1.Approvals = []domain.Approval{
		{ID: "ap-old", ThreadID: "t1", Method: "command/exec", Summary: "old command"},
	}
	snap1.Tasks = []domain.Task{
		{ID: "task-1", Title: "Migrate DB", SourceThreadID: "t1", TargetThreadID: "t2", State: domain.TaskImplementing},
	}
	s.useSnapshot("t1", snap1)
	if len(*delivered) != 0 {
		t.Fatalf("expected 0 notifications on seed, got %+v", *delivered)
	}

	// 1. New tool approval + new requestUserInput approval on t2.
	snap2 := baseNotifySnapshot()
	snap2.Approvals = []domain.Approval{
		{ID: "ap-old", ThreadID: "t1", Method: "command/exec", Summary: "old command"},
		{ID: "ap-tool", ThreadID: "t2", Method: "command/exec", Summary: "Run rm -rf build/"},
		{ID: "ap-ask", ThreadID: "t2", Method: "item/tool/requestUserInput", Summary: `{"questions":[{"id":"q1","question":"Deploy to staging or production?"}]}`},
	}
	snap2.Tasks = snap1.Tasks
	s.useSnapshot("t1", snap2)
	if len(*delivered) != 2 {
		t.Fatalf("expected 2 waiting_input notifications, got %d: %+v", len(*delivered), *delivered)
	}
	if (*delivered)[0].Kind != desktopNotifyWaitingInput || (*delivered)[0].Title != "Agent awaiting approval" || !strings.Contains((*delivered)[0].Body, "rm -rf build/") {
		t.Fatalf("unexpected tool approval notification: %+v", (*delivered)[0])
	}
	if (*delivered)[1].Kind != desktopNotifyWaitingInput || (*delivered)[1].Title != "Agent needs your input" || !strings.Contains((*delivered)[1].Body, "Deploy to staging") {
		t.Fatalf("unexpected user input approval notification: %+v", (*delivered)[1])
	}

	// 2. Non-blocking async_user_input on active background thread t2 arrives via ExtraTimelines.
	snap3 := baseNotifySnapshot()
	snap3.Runs = []domain.Run{
		{ID: "r-bg-ask", ThreadID: "t2", Kind: "agent", State: domain.Running},
	}
	snap3.ExtraTimelines = map[string]domain.ThreadTimeline{
		"t2": {
			Entries: []domain.Entry{
				{ID: "ev-async-1", Kind: "event", Title: "async_user_input", Text: `{"questions":[{"id":"q2","question":"Which port should the server bind?"}]}`},
			},
		},
	}
	snap3.Tasks = snap1.Tasks
	s.useSnapshot("t1", snap3)
	if len(*delivered) != 3 {
		t.Fatalf("expected async_user_input notification (total 3), got %d: %+v", len(*delivered), *delivered)
	}
	if (*delivered)[2].Kind != desktopNotifyWaitingInput || !strings.Contains((*delivered)[2].Body, "Which port") {
		t.Fatalf("unexpected async user input notification: %+v", (*delivered)[2])
	}

	// 3. Collaborative task transitions from implementing -> ready -> notifies on SourceThreadID (t1).
	snap4 := baseNotifySnapshot()
	snap4.Tasks = []domain.Task{
		{ID: "task-1", Title: "Migrate DB", SourceThreadID: "t1", TargetThreadID: "t2", State: domain.TaskReady, Detail: "All migrations verified."},
	}
	s.useSnapshot("t1", snap4)
	if len(*delivered) != 4 {
		t.Fatalf("expected task ready notification (total 4), got %d: %+v", len(*delivered), *delivered)
	}
	if (*delivered)[3].Kind != desktopNotifyCompleted || (*delivered)[3].ThreadID != "t1" || (*delivered)[3].Title != "Task ready for review" {
		t.Fatalf("unexpected task notification: %+v", (*delivered)[3])
	}

	// 4. Switching to an older idle thread with a historical unanswered async_user_input must stay silent.
	snapColdAsync := baseNotifySnapshot()
	snapColdAsync.Threads = append(snapColdAsync.Threads, domain.Thread{ID: "t-old", ProjectID: "p1", Title: "Old thread", Runtime: "codex"})
	snapColdAsync.Timeline = []domain.Entry{
		{ID: "ev-old-ask", Kind: "event", Title: "async_user_input", Text: `{"questions":[{"id":"q-old","question":"Yesterday question?"}]}`},
	}
	s.setSelected("t-old")
	s.useSnapshot("t-old", snapColdAsync)
	if len(*delivered) != 4 {
		t.Fatalf("expected 0 notifications for historical async_user_input on idle thread, got %d: %+v", len(*delivered), *delivered)
	}
}

func TestDesktopNotificationsSettingsFiltersAndGracefulDegradation(t *testing.T) {
	s, delivered := makeNotifyTestDesktop(t)
	s.setSelected("t1")

	seed := baseNotifySnapshot()
	seed.Runs = []domain.Run{
		{ID: "r1", ThreadID: "t1", Kind: "agent", State: domain.Running},
		{ID: "r2", ThreadID: "t2", Kind: "agent", State: domain.Running},
	}
	s.useSnapshot("t1", seed)

	// Disable only completed & enable MuteSound -> error and approval still fire silently, completed is skipped.
	s.runtimeSettings.Notifications = domain.NotificationConfig{
		DisableCompleted: true,
		MuteSound:        true,
	}
	snap := baseNotifySnapshot()
	snap.Runs = []domain.Run{
		{ID: "r1", ThreadID: "t1", Kind: "agent", State: domain.Completed},
		{ID: "r2", ThreadID: "t2", Kind: "agent", State: domain.Failed, Detail: "boom"},
	}
	snap.Approvals = []domain.Approval{
		{ID: "ap1", ThreadID: "t2", Method: "command/exec", Summary: "git push"},
	}
	s.useSnapshot("t1", snap)
	if len(*delivered) != 2 {
		t.Fatalf("expected 2 notifications (error + approval, completed disabled), got %d: %+v", len(*delivered), *delivered)
	}
	for _, n := range *delivered {
		if n.Kind == desktopNotifyCompleted {
			t.Fatalf("completed notification should have been blocked: %+v", n)
		}
		if !n.Silent {
			t.Fatalf("expected Silent=true when MuteSound is enabled: %+v", n)
		}
	}

	// Master DisableAll blocks all event notifications.
	s.runtimeSettings.Notifications = domain.NotificationConfig{DisableAll: true}
	snapAllStart := baseNotifySnapshot()
	snapAllStart.Runs = []domain.Run{{ID: "r3", ThreadID: "t2", Kind: "agent", State: domain.Running}}
	s.useSnapshot("t1", snapAllStart)
	snapAllEnd := baseNotifySnapshot()
	snapAllEnd.Runs = []domain.Run{{ID: "r3", ThreadID: "t2", Kind: "agent", State: domain.Failed, Detail: "err"}}
	snapAllEnd.Approvals = []domain.Approval{{ID: "ap2", ThreadID: "t2", Method: "command/exec", Summary: "run"}}
	s.useSnapshot("t1", snapAllEnd)
	if len(*delivered) != 2 {
		t.Fatalf("expected DisableAll to block all notifications, got %d", len(*delivered))
	}

	// Graceful degradation when OS denies notifications: sets osDenied flag, does not break snapshot state.
	s.runtimeSettings.Notifications = domain.NotificationConfig{}
	s.desktopNotify.deliverOverride = func(n desktopNotification) error {
		return mygo.ErrNotificationsDenied
	}
	s.sendTestDesktopNotification()
	if !s.desktopNotify.osDenied {
		t.Fatal("expected osDenied=true after ErrNotificationsDenied")
	}

	// Non-denied transient error does not flip osDenied to true; recovery clears osDenied.
	s.desktopNotify.deliverOverride = func(n desktopNotification) error {
		return errors.New("temporary error")
	}
	s.sendTestDesktopNotification()
	s.desktopNotify.deliverOverride = func(n desktopNotification) error {
		return nil
	}
	s.sendTestDesktopNotification()
	if s.desktopNotify.osDenied {
		t.Fatal("expected osDenied cleared after successful delivery")
	}
}

func TestDesktopNotificationClickNavigatesToThread(t *testing.T) {
	s, _ := makeNotifyTestDesktop(t)
	snap := baseNotifySnapshot()
	s.setSelected("t1")
	s.useSnapshot("t1", snap)
	s.openSettings(0, "")
	s.workbench.cliMode = true
	s.setPaletteOpen(true)

	// Clicking a notification for t2 exits Settings, CLI mode, and command palette, and selects t2.
	clickID := formatDesktopNotificationID("t2", desktopNotifyCompleted, "r-99")
	s.handleDesktopNotificationClick(clickID)
	if s.selected != "t2" {
		t.Fatalf("selected thread = %q, want %q", s.selected, "t2")
	}
	if s.settings || s.workbench.cliMode || s.paletteOpen {
		t.Fatalf("expected Settings/CLI/Palette closed on notification click, got settings=%v cli=%v palette=%v", s.settings, s.workbench.cliMode, s.paletteOpen)
	}

	// Cold-start deferred click: notification clicked before snapshot hydrates threads.
	cold, _ := makeNotifyTestDesktop(t)
	cold.snapshot = domain.Snapshot{}
	cold.setSelected("")
	cold.handleDesktopNotificationClick(formatDesktopNotificationID("t2", desktopNotifyWaitingInput, "ap-cold"))
	if pending, _ := cold.desktopNotify.peekPendingThread(); pending != "t2" {
		t.Fatalf("expected pendingThreadID = %q before hydration, got %q", "t2", pending)
	}
	cold.useSnapshot("", baseNotifySnapshot())
	if cold.selected != "t2" {
		t.Fatalf("expected cold-start snapshot to navigate to notified thread %q, got %q", "t2", cold.selected)
	}
	if pending, _ := cold.desktopNotify.peekPendingThread(); pending != "" {
		t.Fatalf("expected pendingThreadID cleared after navigation, got %q", pending)
	}
}

func TestDesktopNotificationSettingsUI(t *testing.T) {
	s, delivered := makeNotifyTestDesktop(t)
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.openSettings(0, "")

	tt := ui.NewTester(s.view, 1280, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	// Scroll Settings Tab 0 down so the "桌面通知" section is fully in view.
	tt.Wheel(ui.Point{X: 800, Y: 480}, 0, 780, false, 0)
	tt.Frame()

	if !tt.HasText("桌面通知") || !tt.HasText("启用桌面通知") {
		t.Fatalf("expected desktop notification section in Settings Tab 0, texts=%v", tt.Texts())
	}
	if !tt.HasText("任务完成") || !tt.HasText("等待输入或授权") || !tt.HasText("错误与失败") || !tt.HasText("通知提示音") {
		t.Fatalf("expected per-event notification rows in Settings Tab 0, texts=%v", tt.Texts())
	}

	// Toggle "任务完成" off.
	compSw, ok := tt.AccessByRole(ui.RoleSwitch, "任务完成")
	if !ok || !compSw.Checked {
		t.Fatalf("expected '任务完成' switch enabled initially, ok=%v checked=%v", ok, compSw.Checked)
	}
	tt.ClickAt(ui.Point{X: compSw.Bounds.X + compSw.Bounds.W/2, Y: compSw.Bounds.Y + compSw.Bounds.H/2})
	tt.Frame()
	if s.runtimeSettings.Notifications.AllowsCompleted() {
		t.Fatal("expected completed notifications disabled after toggling switch")
	}
	if !s.settingsDraft.Notifications.DisableCompleted {
		t.Fatal("expected settingsDraft.Notifications synced with runtimeSettings")
	}

	// Click "发送测试" button -> delivers test notification.
	if err := tt.Click("发送测试"); err != nil {
		t.Fatalf("click '发送测试': %v", err)
	}
	tt.Frame()
	if len(*delivered) != 1 || (*delivered)[0].Kind != desktopNotifyTest {
		t.Fatalf("expected 1 test notification delivered, got %+v", *delivered)
	}

	// Simulate OS denial -> displays graceful degradation warning banner.
	s.desktopNotify.deliverOverride = func(n desktopNotification) error {
		return mygo.ErrNotificationsDenied
	}
	s.sendTestDesktopNotification()
	tt.Frame()
	if !tt.HasText("操作系统已禁用 Kephal 的系统通知权限，任务状态仍会在 Kephal 界面中正常显示。") {
		t.Fatalf("expected OS-disabled degradation notice in Settings, texts=%v", tt.Texts())
	}

	// Toggle master switch off -> sets DisableAll.
	masterSw, ok := tt.AccessByRole(ui.RoleSwitch, "启用桌面通知")
	if !ok || !masterSw.Checked {
		t.Fatalf("expected master notification switch enabled initially, ok=%v checked=%v", ok, masterSw.Checked)
	}
	tt.ClickAt(ui.Point{X: masterSw.Bounds.X + masterSw.Bounds.W/2, Y: masterSw.Bounds.Y + masterSw.Bounds.H/2})
	tt.Frame()
	if s.runtimeSettings.Notifications.IsEnabled() {
		t.Fatal("expected master DisableAll=true after toggling master switch off")
	}
}
