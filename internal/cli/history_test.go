package cli

import (
	"bytes"
	"context"
	"fmt"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

var ansiEscapeRe = regexp.MustCompile(`\x1b\[[0-9;?]*[a-zA-Z]`)

func stripANSI(s string) string {
	return ansiEscapeRe.ReplaceAllString(s, "")
}

func makeSampleCLIConversation(turns int) (domain.Thread, []domain.Entry, []domain.Run, []domain.Approval) {
	now := time.Now().UTC().Add(-time.Hour)
	th := domain.Thread{
		ID:           "th-cli-nav-01",
		Title:        "Long CLI Debugging Session",
		Runtime:      "codex",
		LastActiveAt: now,
	}
	var entries []domain.Entry
	var runs []domain.Run
	seq := int64(1)
	for i := 1; i <= turns; i++ {
		runID := fmt.Sprintf("run-%02d", i)
		st := domain.Completed
		if i == 3 {
			st = domain.Failed
		} else if i == 6 {
			st = domain.Interrupted
		}
		runs = append(runs, domain.Run{ID: runID, ThreadID: th.ID, Kind: "agent", State: st})
		entries = append(entries,
			domain.Entry{
				Seq:   seq,
				ID:    fmt.Sprintf("in-%02d", i),
				RunID: runID,
				Kind:  "input",
				Title: "User",
				Text:  fmt.Sprintf("用户需求第 %02d 轮：请检查模块 %02d 的长对话滚动定位。", i, i),
			},
			domain.Entry{
				Seq:    seq + 1,
				ID:     fmt.Sprintf("asst-%02d", i),
				RunID:  runID,
				Kind:   "assistant",
				Title:  "Codex",
				Status: "completed",
				Text:   fmt.Sprintf("第 %02d 轮详细分析：\n1. 核查布局宽度与行号映射\n2. 核查跳转定位后首行可见性\n3. 校验小终端降级行为\n", i),
			},
		)
		seq += 2
		if i == 3 {
			entries = append(entries, domain.Entry{
				Seq:    seq,
				ID:     "err-03",
				RunID:  runID,
				Kind:   "result",
				Status: string(domain.Failed),
				Text:   "compile error: undefined symbol in worker.go",
			})
			seq++
		}
		if i == 6 {
			entries = append(entries, domain.Entry{
				Seq:    seq,
				ID:     "int-06",
				RunID:  runID,
				Kind:   "result",
				Status: string(domain.Interrupted),
				Text:   "interrupted by user before deployment",
			})
			seq++
		}
		if i == 7 {
			entries = append(entries, domain.Entry{
				Seq:   seq,
				ID:    "ask-07",
				RunID: runID,
				Kind:  "event",
				Title: "async_user_input",
				Text:  `{"questions":[{"id":"q1","question":"确认继续执行数据库迁移吗？","options":[{"label":"继续"},{"label":"取消"}]}]}`,
			})
			seq++
		}
	}
	approvals := []domain.Approval{{
		ID:       "ap-live-1",
		ThreadID: th.ID,
		Method:   "exec",
		Summary:  "Approve git push to release branch",
		State:    "pending",
	}}
	return th, entries, runs, approvals
}

func TestCLIHistoryViewerKeyboardNavigationAndKeyMarkers(t *testing.T) {
	th, entries, runs, approvals := makeSampleCLIConversation(8)
	v := newHistoryViewer(th, entries, runs, approvals, false, 96, 18)

	// Starts at end (100%).
	if v.PositionPercent() != 100 || v.top != v.maxTop() {
		t.Fatalf("expected viewer to start at end (100%%), got top=%d maxTop=%d pct=%d", v.top, v.maxTop(), v.PositionPercent())
	}
	if !v.showRail() {
		t.Fatal("expected right scrollbar rail enabled at width=96")
	}

	// Verify marker categories exist: 8 user + 1 error + 1 interrupted + 2 waiting (async ask + pending approval).
	kinds := map[historyMarkerKind]int{}
	for _, m := range v.markers {
		kinds[m.Kind]++
	}
	if kinds[historyMarkerUser] != 8 || kinds[historyMarkerError] != 1 || kinds[historyMarkerInterrupted] != 1 || kinds[historyMarkerWaiting] != 2 {
		t.Fatalf("unexpected key marker counts: %+v", kinds)
	}

	// 'g' jumps to beginning (0%).
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'g'})
	if v.top != 0 || v.PositionPercent() != 0 {
		t.Fatalf("expected 'g' to jump to top (0%%), got top=%d pct=%d", v.top, v.PositionPercent())
	}

	// 'e' jumps directly to the error marker and makes it visibly rendered in viewport.
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'e'})
	active := v.ActiveMarkerIndex()
	if active < 0 || v.markers[active].Kind != historyMarkerError {
		t.Fatalf("expected 'e' to jump to error marker, got active=%d (%+v)", active, v.markers)
	}
	errLine := v.markers[active].Line
	if errLine < v.top || errLine >= v.top+v.bodyRows() {
		t.Fatalf("error marker line %d not visible in viewport [%d, %d)", errLine, v.top, v.top+v.bodyRows())
	}
	frame := stripANSI(v.Render())
	if !strings.Contains(frame, "compile error: undefined symbol") {
		t.Fatalf("expected error message content visible in rendered frame:\n%s", frame)
	}

	// Next 'e' jumps to interrupted marker.
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'e'})
	active = v.ActiveMarkerIndex()
	if active < 0 || v.markers[active].Kind != historyMarkerInterrupted {
		t.Fatalf("expected second 'e' to jump to interrupted marker, got active=%d", active)
	}

	// 'w' jumps to waiting-for-input marker.
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'w'})
	active = v.ActiveMarkerIndex()
	if active < 0 || v.markers[active].Kind != historyMarkerWaiting {
		t.Fatalf("expected 'w' to jump to waiting marker, got active=%d", active)
	}
	frame = stripANSI(v.Render())
	if !strings.Contains(frame, "确认继续执行数据库迁移吗") {
		t.Fatalf("expected waiting-for-input question visible in rendered frame:\n%s", frame)
	}

	// Another 'w' advances to the pending approval marker.
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'w'})
	active = v.ActiveMarkerIndex()
	if active < 0 || v.markers[active].Kind != historyMarkerWaiting || !v.markers[active].Pending {
		t.Fatalf("expected second 'w' to land on pending approval marker, got active=%d", active)
	}
	frame = stripANSI(v.Render())
	if !strings.Contains(frame, "Approve git push") {
		t.Fatalf("expected pending approval visible in rendered frame:\n%s", frame)
	}

	// 'U' jumps backward to a User marker; 'G' jumps to end.
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'U'})
	if active = v.ActiveMarkerIndex(); active < 0 || v.markers[active].Kind != historyMarkerUser {
		t.Fatalf("expected 'U' to jump to previous User marker, got active=%d", active)
	}
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'G'})
	if v.top != v.maxTop() || v.PositionPercent() != 100 {
		t.Fatalf("expected 'G' to jump to end, got top=%d maxTop=%d", v.top, v.maxTop())
	}
}

func TestCLIHistoryViewerMessagePickerFilterAndJump(t *testing.T) {
	th, entries, runs, approvals := makeSampleCLIConversation(8)
	v := newHistoryViewer(th, entries, runs, approvals, false, 88, 16)

	// Open picker with 'm', filter to errors/interruptions with '3', move down to interrupted, press Enter.
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'm'})
	if v.mode != historyModePicker {
		t.Fatalf("expected picker mode after 'm', got %v", v.mode)
	}
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: '3'})
	pickerFrame := stripANSI(v.Render())
	if !strings.Contains(pickerFrame, "ERROR") || !strings.Contains(pickerFrame, "INT") {
		t.Fatalf("expected filtered picker to list error & interrupted markers:\n%s", pickerFrame)
	}
	v.HandleKey(historyKey{Kind: hkeyDown})
	v.HandleKey(historyKey{Kind: hkeyEnter})
	if v.mode != historyModeBrowse {
		t.Fatalf("expected Enter to return to browse mode, got %v", v.mode)
	}
	active := v.ActiveMarkerIndex()
	if active < 0 || v.markers[active].Kind != historyMarkerInterrupted {
		t.Fatalf("expected picker jump to land on interrupted marker, got active=%d", active)
	}
	frame := stripANSI(v.Render())
	if !strings.Contains(frame, "interrupted by user") {
		t.Fatalf("expected jumped interrupted message visible in viewport:\n%s", frame)
	}
}

func TestCLIHistoryViewerSmallTerminalAndShortConversation(t *testing.T) {
	// Small terminal (40x10): rail auto-hides, every line stays within 40 display columns, keyboard nav still works.
	th, entries, runs, approvals := makeSampleCLIConversation(5)
	v := newHistoryViewer(th, entries, runs, approvals, false, 40, 10)
	if v.showRail() {
		t.Fatal("expected scrollbar rail hidden on narrow 40-column terminal")
	}
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'g'})
	v.HandleKey(historyKey{Kind: hkeyRune, Rune: 'e'})
	frame := stripANSI(v.Render())
	rows := strings.Split(frame, "\r\n")
	if len(rows) != 10 {
		t.Fatalf("expected exactly 10 rendered rows for height=10, got %d", len(rows))
	}
	for i, row := range rows {
		if w := displayWidth(row); w > 40 {
			t.Fatalf("row %d exceeded 40 display columns (width=%d): %q", i, w, row)
		}
	}

	// Short conversation (1 turn, fits entirely in viewport) + empty conversation: no panics, 100%.
	thShort, shortEntries, shortRuns, _ := makeSampleCLIConversation(1)
	vs := newHistoryViewer(thShort, shortEntries, shortRuns, nil, false, 80, 24)
	if vs.PositionPercent() != 100 || vs.maxTop() != 0 {
		t.Fatalf("expected short conversation to fit without scroll, maxTop=%d pct=%d", vs.maxTop(), vs.PositionPercent())
	}
	vs.HandleKey(historyKey{Kind: hkeyRune, Rune: 'n'})
	vs.HandleKey(historyKey{Kind: hkeyRune, Rune: 'p'})
	if !strings.Contains(stripANSI(vs.Render()), "用户需求第 01 轮") {
		t.Fatal("expected short conversation content clearly visible")
	}

	vEmpty := newHistoryViewer(domain.Thread{ID: "empty"}, nil, nil, nil, false, 32, 8)
	vEmpty.HandleKey(historyKey{Kind: hkeyRune, Rune: 'n'})
	vEmpty.HandleKey(historyKey{Kind: hkeyRune, Rune: 'm'})
	vEmpty.HandleKey(historyKey{Kind: hkeyEscape})
	if quit := vEmpty.HandleKey(historyKey{Kind: hkeyRune, Rune: 'q'}); !quit {
		t.Fatal("expected 'q' to quit viewer")
	}
}

func TestCLIHistoryKeyDecoder(t *testing.T) {
	cases := []struct {
		in   []byte
		want historyKey
	}{
		{[]byte("\x1b[A"), historyKey{Kind: hkeyUp}},
		{[]byte("\x1b[B"), historyKey{Kind: hkeyDown}},
		{[]byte("\x1b[5~"), historyKey{Kind: hkeyPageUp}},
		{[]byte("\x1b[6~"), historyKey{Kind: hkeyPageDown}},
		{[]byte("\x1b[H"), historyKey{Kind: hkeyHome}},
		{[]byte("\x1b[F"), historyKey{Kind: hkeyEnd}},
		{[]byte("\x1b[1~"), historyKey{Kind: hkeyHome}},
		{[]byte("\x1b[4~"), historyKey{Kind: hkeyEnd}},
		{[]byte("\r"), historyKey{Kind: hkeyEnter}},
		{[]byte("\t"), historyKey{Kind: hkeyTab}},
		{[]byte{0x03}, historyKey{Kind: hkeyCtrlC}},
		{[]byte{0x04}, historyKey{Kind: hkeyCtrlD}},
		{[]byte{0x15}, historyKey{Kind: hkeyCtrlU}},
		{[]byte("g"), historyKey{Kind: hkeyRune, Rune: 'g'}},
		{[]byte("G"), historyKey{Kind: hkeyRune, Rune: 'G'}},
	}
	for _, tc := range cases {
		got, n := decodeHistoryKey(tc.in)
		if got != tc.want || n != len(tc.in) {
			t.Fatalf("decodeHistoryKey(%q) = (%+v, %d), want (%+v, %d)", tc.in, got, n, tc.want, len(tc.in))
		}
	}
}

func TestRunHistoryIPCListMarkersJSONAndPagination(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	defer ln.Close()

	th, entries, runs, approvals := makeSampleCLIConversation(4)
	split := len(entries) / 2
	olderPage := entries[:split]
	recentPage := entries[split:]

	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			switch req.Method {
			case "snapshot":
				var p app.ThreadParams
				_ = json.Unmarshal(req.Params, &p)
				snap := domain.Snapshot{
					Threads:   []domain.Thread{th},
					Runs:      runs,
					Approvals: approvals,
				}
				if p.ThreadID == th.ID {
					snap.Timeline = recentPage
					snap.HasOlder = true
				}
				return snap, nil
			case "history":
				return app.History{Entries: olderPage, HasOlder: false}, nil
			default:
				return nil, fmt.Errorf("unexpected method %s", req.Method)
			}
		})
	}()

	client := ipc.Client{DataDir: dir}
	runWithArgs := func(args ...string) string {
		var out, errBuf bytes.Buffer
		ioCfg := historyIO{
			Stdin:    strings.NewReader(""),
			Stdout:   &out,
			Stderr:   &errBuf,
			EnsureFn: func(context.Context, ipc.Client) error { return nil },
		}
		if err := runHistory(ctx, client, ioCfg, args); err != nil {
			t.Fatalf("runHistory(%v) failed: %v (stderr=%s)", args, err, errBuf.String())
		}
		return out.String()
	}

	listOut := runWithArgs("--list")
	if !strings.Contains(listOut, th.ID) || !strings.Contains(listOut, th.Title) {
		t.Fatalf("expected --list to include thread metadata, got:\n%s", listOut)
	}

	markersOut := runWithArgs(th.ID[:8], "--markers")
	if !strings.Contains(markersOut, "用户需求第 01 轮") || !strings.Contains(markersOut, "Error") || !strings.Contains(markersOut, "Waiting") {
		t.Fatalf("expected --markers (with backward pagination) to include early user, error, and waiting markers, got:\n%s", markersOut)
	}

	jsonOut := runWithArgs("--json")
	var parsed struct {
		Thread  domain.Thread   `json:"thread"`
		Entries []domain.Entry  `json:"entries"`
		Markers []historyMarker `json:"markers"`
	}
	if err := json.Unmarshal([]byte(jsonOut), &parsed); err != nil {
		t.Fatalf("decode --json output: %v\n%s", err, jsonOut)
	}
	if parsed.Thread.ID != th.ID || len(parsed.Entries) != len(entries) || len(parsed.Markers) < 6 {
		t.Fatalf("unexpected --json payload: thread=%s entries=%d markers=%d", parsed.Thread.ID, len(parsed.Entries), len(parsed.Markers))
	}
}

func TestHistoryViewerInitialRenderWidthAndLongTitleHeader(t *testing.T) {
	th, entries, runs, approvals := makeSampleCLIConversation(10)
	th.Title = "超长会话标题测试：这是一个用来验证终端顶栏不会截断进度百分比和关键消息计数的极长标题-extra-long-conversation-title"
	// Add a long single-line message that would overflow terminal width if contentWidth failed to reserve the rail on initial layout.
	entries = append(entries, domain.Entry{
		Seq:   999,
		ID:    "long-wrap-line",
		RunID: "run-10",
		Kind:  "assistant",
		Title: "Codex",
		Text:  strings.Repeat("abcdefghij", 18),
	})

	for _, width := range []int{28, 48, 54, 64, 80, 120} {
		v := newHistoryViewer(th, entries, runs, approvals, false, width, 18)
		frame := v.Render()
		rows := strings.Split(frame, "\r\n")
		if len(rows) != 18 {
			t.Fatalf("width=%d: expected 18 terminal rows, got %d", width, len(rows))
		}
		for rIdx, row := range rows {
			plain := stripANSI(row)
			if dw := displayWidth(plain); dw > width {
				t.Fatalf("width=%d row=%d overflowed terminal width (%d > %d): %q", width, rIdx, dw, width, plain)
			}
		}

		// Header must fit within terminal width without clipping scroll progress or marker indicator.
		hdr := v.headerText()
		if dw := displayWidth(hdr); dw > width {
			t.Fatalf("width=%d: headerText width %d exceeds %d: %q", width, dw, width, hdr)
		}
		if !strings.Contains(hdr, "%") {
			t.Fatalf("width=%d: expected scroll percentage preserved in header, got %q", width, hdr)
		}
		if width >= 54 {
			if !strings.Contains(hdr, "L ") || !strings.Contains(hdr, "/") {
				t.Fatalf("width=%d: expected full line range preserved in wide header, got %q", width, hdr)
			}
			// Initial wrap before any Resize must reserve the scrollbar rail (cw = width - 3).
			cw := v.contentWidth()
			if cw != width-3 {
				t.Fatalf("width=%d: expected contentWidth=%d, got %d", width, width-3, cw)
			}
			for i, ln := range v.lines {
				if dw := displayWidth(ln.plain); dw > cw {
					t.Fatalf("width=%d line=%d exceeded contentWidth %d (%d): %q", width, i, cw, dw, ln.plain)
				}
			}
		}
	}
}
