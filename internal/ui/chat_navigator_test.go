package ui

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

func buildLongNavTestDesktop(t *testing.T, turns int) (*desktop, *sessionView) {
	t.Helper()
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.Appearance = "light"
	s.prefs.SidebarHidden = true
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	v := s.session(s.selected)
	v.history = nil
	v.historyIndex = nil
	v.timelineCache = timelineCache{}

	now := time.Now().UTC().Add(-time.Hour)
	snap := s.snapshot
	snap.Timeline = nil
	seq := int64(1)
	for i := 1; i <= turns; i++ {
		runID := fmt.Sprintf("nav-run-%02d", i)
		state := domain.Completed
		if i == 4 {
			state = domain.Failed
		} else if i == 7 {
			state = domain.Interrupted
		}
		snap.Runs = append(snap.Runs, domain.Run{
			ID:         runID,
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      state,
			CreatedAt:  now.Add(time.Duration(i) * time.Minute),
			StartedAt:  now.Add(time.Duration(i) * time.Minute),
			FinishedAt: now.Add(time.Duration(i)*time.Minute + 15*time.Second),
		})
		snap.Timeline = append(snap.Timeline, domain.Entry{
			Seq:   seq,
			ID:    fmt.Sprintf("nav-in-%02d", i),
			RunID: runID,
			Kind:  "input",
			Title: "User",
			Text:  fmt.Sprintf("关键问题第 %02d 轮\n详细背景说明：定位长对话里的消息与错误上下文 %02d。", i, i),
		})
		seq++
		snap.Timeline = append(snap.Timeline, domain.Entry{
			Seq:    seq,
			ID:     fmt.Sprintf("nav-asst-%02d", i),
			RunID:  runID,
			Kind:   "assistant",
			Title:  "Codex",
			Status: "completed",
			Text:   fmt.Sprintf("## 第 %02d 轮回复\n\n这是较长的回复段落，用于撑开对话高度以验证滚动定位和跳转。\n\n- 校验项 A-%02d\n- 校验项 B-%02d\n- 校验项 C-%02d\n", i, i, i, i),
		})
		seq++
		if i == 4 {
			snap.Timeline = append(snap.Timeline, domain.Entry{
				Seq:    seq,
				ID:     "nav-err-04",
				RunID:  runID,
				Kind:   "result",
				Status: string(domain.Failed),
				Text:   "build failed: exit status 2 in pkg/worker",
			})
			seq++
		}
		if i == 7 {
			snap.Timeline = append(snap.Timeline, domain.Entry{
				Seq:    seq,
				ID:     "nav-int-07",
				RunID:  runID,
				Kind:   "result",
				Status: string(domain.Interrupted),
				Text:   "Stopped by user during migration check",
			})
			seq++
		}
		if i == 9 {
			snap.Timeline = append(snap.Timeline, domain.Entry{
				Seq:    seq,
				ID:     "nav-ask-09",
				RunID:  runID,
				Kind:   "event",
				Title:  "async_user_input",
				Status: "completed",
				Text:   `{"questions":[{"id":"q1","header":"部署确认","question":"是否立即切换到生产配置？","options":[{"label":"切换"},{"label":"稍后"}]}]}`,
			})
			seq++
		}
	}
	s.useSnapshot(s.selected, snap)
	return s, s.session(s.selected)
}

func findAccessByPrefix(tt *ui.Tester, prefix string) (ui.Rect, string, bool) {
	for _, acc := range tt.AccessAll() {
		if strings.HasPrefix(acc.Name, prefix) && acc.Bounds.W > 0 && acc.Bounds.H > 0 {
			return acc.Bounds, acc.Name, true
		}
	}
	return ui.Rect{}, "", false
}

func TestExtractChatNavMarkersCoversKeyMessageTypes(t *testing.T) {
	s, v := buildLongNavTestDesktop(t, 10)
	listRows := s.timelineListRows(s.selected, v)
	approvals := []domain.Approval{{
		ID:       "ap-1",
		ThreadID: s.selected,
		Method:   "exec",
		Summary:  "Approve running database migration script",
		State:    "pending",
	}}
	markers := extractChatNavMarkers(s, listRows, approvals, nil)

	counts := map[chatNavMarkerKind]int{}
	for _, m := range markers {
		counts[m.kind]++
		if m.title == "" {
			t.Fatalf("marker %+v has empty title", m)
		}
	}
	if counts[navMarkerUser] != 10 {
		t.Fatalf("expected 10 user markers, got %d (%+v)", counts[navMarkerUser], counts)
	}
	if counts[navMarkerError] < 1 {
		t.Fatalf("expected at least 1 error marker, got %+v", counts)
	}
	if counts[navMarkerInterrupted] < 1 {
		t.Fatalf("expected at least 1 interrupted marker, got %+v", counts)
	}
	if counts[navMarkerWaiting] != 2 {
		t.Fatalf("expected 2 waiting markers (async ask + live approval), got %d (%+v)", counts[navMarkerWaiting], counts)
	}
	last := markers[len(markers)-1]
	if last.kind != navMarkerWaiting || !last.pending || !last.scrollToEnd {
		t.Fatalf("expected trailing live approval marker with pending & scrollToEnd, got %+v", last)
	}
}

func TestSampleNavMarkerIndicesPreservesPriorityAndEndpoints(t *testing.T) {
	markers := make([]chatNavMarker, 120)
	for i := range markers {
		kind := navMarkerUser
		if i == 23 {
			kind = navMarkerError
		} else if i == 61 {
			kind = navMarkerInterrupted
		} else if i == 94 {
			kind = navMarkerWaiting
		}
		markers[i] = chatNavMarker{listIndex: i * 2, kind: kind, title: fmt.Sprintf("m-%d", i)}
	}
	sampled := sampleNavMarkerIndices(markers, 20, 48)
	if len(sampled) != 20 {
		t.Fatalf("expected 20 sampled slots, got %d", len(sampled))
	}
	has := make(map[int]bool, len(sampled))
	for i, idx := range sampled {
		has[idx] = true
		if i > 0 && sampled[i-1] >= idx {
			t.Fatalf("sampled indices must be strictly increasing: %v", sampled)
		}
	}
	for _, must := range []int{0, 23, 48, 61, 94, 119} {
		if !has[must] {
			t.Fatalf("expected index %d to be preserved in sampled slots %v", must, sampled)
		}
	}
}

func TestChatNavigatorHoverPreviewClickJumpAndScrollToBottom(t *testing.T) {
	s, v := buildLongNavTestDesktop(t, 12)
	tt, _ := newTesterWithContext(s.view, 1120, 740)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 600*time.Millisecond)

	if v.timelineScroll.MaxY() < 300 {
		t.Fatalf("expected tall scrollable conversation, got maxY=%.1f", v.timelineScroll.MaxY())
	}

	railRect, railLabel, ok := findAccessByPrefix(tt, s.tr("Conversation navigator"))
	if !ok {
		t.Fatalf("expected conversation navigator rail in accessibility tree")
	}
	if !strings.Contains(railLabel, "%") || !strings.Contains(railLabel, "/") {
		t.Fatalf("expected position feedback (index/total and %%) in rail label, got %q", railLabel)
	}

	// Hover near the top tick of the rail -> preview card for Turn 1 must appear.
	topTick := ui.Point{X: railRect.X + railRect.W*0.5, Y: railRect.Y + 10}
	tt.MoveTo(topTick)
	tt.Frame()
	tt.Frame()
	if !tt.HasText("关键问题第 01 轮") {
		t.Fatalf("expected hover preview card to display first user message headline, texts=%v", tt.Texts())
	}
	if !tt.HasText(s.tr("User message")) {
		t.Fatalf("expected hover preview card to display marker type label, texts=%v", tt.Texts())
	}

	// Click the top tick -> jumps cleanly to Turn 1, makes it visible, and shows PR #10's Scroll to bottom pill.
	tt.PressButton(topTick, 0, 1)
	tt.ReleaseButton(topTick, 0)
	settleTesterFrames(tt, 350*time.Millisecond)
	// Move pointer away so preview card dismisses and we assert on the actual timeline viewport.
	tt.MoveTo(ui.Point{X: 560, Y: 320})
	tt.Frame()
	tt.Frame()

	if v.timelineScroll.Y() > 80 {
		t.Fatalf("expected clicking first marker to scroll near top, got y=%.1f (maxY=%.1f)", v.timelineScroll.Y(), v.timelineScroll.MaxY())
	}
	if !tt.HasText("关键问题第 01 轮") {
		t.Fatalf("expected Turn 1 message to be visibly rendered after jumping to top")
	}
	if !tt.HasText(s.tr("Scroll to bottom")) {
		t.Fatalf("expected PR #10 Scroll to bottom pill to remain active after jumping up")
	}

	// Clicking Scroll to bottom still returns to the end cleanly.
	if err := tt.Click(s.tr("Scroll to bottom")); err != nil {
		t.Fatalf("click Scroll to bottom: %v", err)
	}
	settleTesterFrames(tt, 450*time.Millisecond)
	if v.canScrollToBottom() || tt.HasText(s.tr("Scroll to bottom")) {
		t.Fatalf("expected Scroll to bottom to reach end and hide pill (y=%.1f maxY=%.1f)", v.timelineScroll.Y(), v.timelineScroll.MaxY())
	}
}

func TestChatNavigatorDragScrubbingAndKeyboardStep(t *testing.T) {
	s, v := buildLongNavTestDesktop(t, 12)
	tt, _ := newTesterWithContext(s.view, 1120, 740)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 500*time.Millisecond)

	railRect, _, ok := findAccessByPrefix(tt, s.tr("Conversation navigator"))
	if !ok {
		t.Fatal("expected conversation navigator rail")
	}
	maxY := v.timelineScroll.MaxY()
	if maxY < 300 {
		t.Fatalf("expected scrollable timeline, maxY=%.1f", maxY)
	}

	// Drag from bottom of rail up to roughly 30% -> timeline scrubs smoothly upward.
	startPt := ui.Point{X: railRect.X + railRect.W*0.5, Y: railRect.Y + railRect.H - 10}
	midPt := ui.Point{X: railRect.X + railRect.W*0.5, Y: railRect.Y + railRect.H*0.28}
	tt.PressButton(startPt, 0, 1)
	tt.Frame()
	tt.MoveTo(midPt)
	tt.Frame()
	tt.Frame()
	midY := v.timelineScroll.Y()
	tt.ReleaseButton(midPt, 0)
	tt.Frame()

	if midY >= maxY*0.75 {
		t.Fatalf("expected dragging upward on rail to scrub timeline upward, got y=%.1f maxY=%.1f", midY, maxY)
	}

	// Keyboard shortcut Cmd|Alt+Up jumps to an earlier key marker.
	yBefore := v.timelineScroll.Y()
	tt.Key(ui.Cmd|ui.Alt, ui.KeyUp)
	settleTesterFrames(tt, 300*time.Millisecond)
	if v.timelineScroll.Y() >= yBefore {
		t.Fatalf("expected Cmd|Alt+Up to jump upward to previous key marker (before=%.1f after=%.1f)", yBefore, v.timelineScroll.Y())
	}
}

func TestChatNavigatorShortConversationAndNarrowWindow(t *testing.T) {
	// 1. Short 1-turn non-scrollable conversation keeps the rail hidden.
	sShort, _ := buildLongNavTestDesktop(t, 1)
	ttShort := ui.NewTester(sShort.view, 1120, 740)
	ttShort.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttShort.Frame()
	settleTesterFrames(ttShort, 300*time.Millisecond)
	if _, lbl, found := findAccessByPrefix(ttShort, sShort.tr("Conversation navigator")); found {
		t.Fatalf("expected navigator rail hidden on short single-turn conversation, found %q", lbl)
	}

	// 2. Narrow compact window (480x620) viewing the Conversation tab: rail stays tucked in left margin without squeezing content.
	sNarrow, _ := buildLongNavTestDesktop(t, 10)
	sNarrow.setNarrowPage(1)
	ttNarrow := ui.NewTester(sNarrow.view, 480, 620)
	ttNarrow.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttNarrow.Frame()
	settleTesterFrames(ttNarrow, 400*time.Millisecond)

	railRect, _, ok := findAccessByPrefix(ttNarrow, sNarrow.tr("Conversation navigator"))
	if !ok {
		t.Fatal("expected navigator rail available on narrow 480px window for long conversation")
	}
	if railRect.W > 24 || railRect.X+railRect.W > 28 {
		t.Fatalf("narrow rail must stay compact inside left margin without squeezing prose, got bounds=%+v", railRect)
	}
	// Hovering in narrow window still shows preview card cleanly inside viewport bounds.
	ttNarrow.MoveTo(ui.Point{X: railRect.X + railRect.W*0.5, Y: railRect.Y + 12})
	ttNarrow.Frame()
	ttNarrow.Frame()
	if !ttNarrow.HasText("关键问题第 01 轮") {
		t.Fatalf("expected hover preview to work on narrow window, texts=%v", ttNarrow.Texts())
	}
	if b, found := ttNarrow.Find("关键问题第 01 轮"); found && b.X+b.W > 480 {
		t.Fatalf("hover preview text overflowed narrow 480px viewport: %+v", b)
	}
}

func TestChatNavigatorArrivalHighlightZeroLayoutShift(t *testing.T) {
	// 1. Self-highlighted bubble rows vs full-row highlight routing.
	inRow := timelineListRow{kind: timelineListContent, key: "u1", model: &timelineRow{kind: timelineRowEntry, entry: domain.Entry{ID: "u1", Kind: "input"}}}
	steerRow := timelineListRow{kind: timelineListContent, key: "s1", model: &timelineRow{kind: timelineRowEntry, entry: domain.Entry{ID: "s1", Kind: "steer"}}}
	foldedIn := inRow
	foldedIn.folded = true
	errRow := timelineListRow{kind: timelineListContent, key: "e1", model: &timelineRow{kind: timelineRowEntry, entry: domain.Entry{ID: "e1", Kind: "result", Status: string(domain.Failed)}}}
	intrRow := timelineListRow{kind: timelineListContent, key: "i1", model: &timelineRow{kind: timelineRowInterruptedBar}}

	if !isNavSelfHighlightedRow(inRow) || !isNavSelfHighlightedRow(steerRow) {
		t.Fatal("expected input and steer rows to paint arrival highlight directly on their bubble")
	}
	if isNavSelfHighlightedRow(foldedIn) || isNavSelfHighlightedRow(errRow) || isNavSelfHighlightedRow(intrRow) {
		t.Fatal("expected folded, error, and interrupted rows to use full-row highlight")
	}

	// 2. Asymmetric rounded-rect contour path stays strictly inside its inset rect.
	r := ui.Rect{X: 10, Y: 20, W: 240, H: 64}
	bounds := roundedRectRadiiPath(r, [4]float32{17, 17, 5, 17}).Bounds()
	if bounds.X < r.X-0.5 || bounds.Y < r.Y-0.5 || bounds.X+bounds.W > r.X+r.W+0.5 || bounds.Y+bounds.H > r.Y+r.H+0.5 {
		t.Fatalf("roundedRectRadiiPath bounds %+v escaped source rect %+v", bounds, r)
	}

	// 3a. Highlighting a user message bubble causes zero horizontal/vertical layout shift.
	sBubble, vBubble := buildLongNavTestDesktop(t, 1)
	ttBubble := ui.NewTester(sBubble.view, 1120, 740)
	ttBubble.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttBubble.Frame()
	settleTesterFrames(ttBubble, 300*time.Millisecond)

	msgText := "关键问题第 01 轮\n详细背景说明：定位长对话里的消息与错误上下文 01。"
	beforeMsg, found := ttBubble.Find(msgText)
	if !found {
		t.Fatalf("expected user message visible before bubble highlight, texts=%v", ttBubble.Texts())
	}
	vBubble.rxInit().navHighlightKey.Set("nav-in-01")
	ttBubble.Frame()
	duringMsg, found := ttBubble.Find(msgText)
	if !found {
		t.Fatal("expected user message visible during bubble highlight")
	}
	if absF32(duringMsg.X-beforeMsg.X) > 0.1 || absF32(duringMsg.Y-beforeMsg.Y) > 0.1 {
		t.Fatalf("bubble arrival highlight shifted message layout: before=%+v during=%+v", beforeMsg, duringMsg)
	}
	vBubble.rxInit().navHighlightKey.Set("")
	ttBubble.Frame()

	// 3b. Highlighting a full-width error row also causes zero horizontal/vertical layout shift.
	sErr, vErr := buildLongNavTestDesktop(t, 4)
	ttErr := ui.NewTester(sErr.view, 1120, 740)
	ttErr.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttErr.Frame()
	settleTesterFrames(ttErr, 300*time.Millisecond)

	beforeErr, found := ttErr.Find("build failed: exit status 2 in pkg/worker")
	if !found {
		t.Fatal("expected failed result row visible before row highlight")
	}
	vErr.rxInit().navHighlightKey.Set("nav-err-04")
	ttErr.Frame()
	duringErr, found := ttErr.Find("build failed: exit status 2 in pkg/worker")
	if !found {
		t.Fatal("expected failed result row visible during row highlight")
	}
	if absF32(duringErr.X-beforeErr.X) > 0.1 || absF32(duringErr.Y-beforeErr.Y) > 0.1 {
		t.Fatalf("full-row arrival highlight shifted error row layout: before=%+v during=%+v", beforeErr, duringErr)
	}
	vErr.rxInit().navHighlightKey.Set("")
	ttErr.Frame()
}
