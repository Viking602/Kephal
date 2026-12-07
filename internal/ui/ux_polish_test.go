package ui

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestKubaiThemeAdaptiveMotionColors(t *testing.T) {
	fireflyLight := resolvePalette("spring-missive", false, ui.Preferences{})
	fireflyDark := resolvePalette("spring-missive", true, ui.Preferences{})
	nebulaLight := resolvePalette("nebula", false, ui.Preferences{})
	nebulaDark := resolvePalette("nebula", true, ui.Preferences{})

	fl := resolveKubaiThemeColors(fireflyLight, false, phaseThinking)
	fd := resolveKubaiThemeColors(fireflyDark, true, phaseThinking)
	nl := resolveKubaiThemeColors(nebulaLight, false, phaseThinking)
	nd := resolveKubaiThemeColors(nebulaDark, true, phaseThinking)

	if fl.Primary == nl.Primary {
		t.Fatalf("expected FireFly Light (%v) and Nebula Light (%v) to produce distinct primary colors", fl.Primary, nl.Primary)
	}
	if fd.Primary == nd.Primary || fd.Secondary == nd.Secondary {
		t.Fatalf("expected FireFly Dark (%+v) and Nebula Dark (%+v) to produce distinct theme colors", fd, nd)
	}
	if fl.Primary == fd.Primary {
		t.Fatalf("expected FireFly Light (%v) and FireFly Dark (%v) to adapt across brightness modes", fl.Primary, fd.Primary)
	}

	doneC := resolveKubaiThemeColors(fireflyDark, true, phaseDone)
	errC := resolveKubaiThemeColors(fireflyDark, true, phaseError)
	waitC := resolveKubaiThemeColors(fireflyDark, true, phaseApproval)
	if doneC.Primary == errC.Primary || waitC.Primary == errC.Primary {
		t.Fatalf("expected distinct semantic colors for done=%v error=%v wait=%v", doneC.Primary, errC.Primary, waitC.Primary)
	}

	if kubaiKindForOrbPhase(phaseThinking) != kubaiMotionBrain {
		t.Fatalf("expected phaseThinking to map to kubaiMotionBrain, got %v", kubaiKindForOrbPhase(phaseThinking))
	}
	if kubaiKindForOrbMode(orbThinking) != kubaiMotionBrain {
		t.Fatalf("expected orbThinking to map to kubaiMotionBrain, got %v", kubaiKindForOrbMode(orbThinking))
	}
	// Verify two-stage icon morph choreography separates exit & entry cleanly without double-exposure clash.
	outOp0, _, _, _, inOp0, _, _, _, _ := kubaiMorphStageCurves(0)
	outOpMid, outScMid, _, _, inOpMid, inScMid, _, _, pulseMid := kubaiMorphStageCurves(0.45)
	outOpEnd, _, _, _, inOpEnd, inScEnd, _, _, _ := kubaiMorphStageCurves(1)
	if outOp0 != 1 || inOp0 != 0 || outOpEnd != 0 || inOpEnd != 1 || inScEnd != 1 {
		t.Fatalf("invalid morph boundary values: start=(%.2f,%.2f) end=(%.2f,%.2f,%.2f)", outOp0, inOp0, outOpEnd, inOpEnd, inScEnd)
	}
	if !(outOpMid < 0.25 && outScMid < 0.78 && inOpMid > 0.15 && inScMid < 1.0 && pulseMid > 0.9) {
		t.Fatalf("expected smooth staggered exit/entry morph curves at u=0.45, got out=(op=%.2f,sc=%.2f) in=(op=%.2f,sc=%.2f) pulse=%.2f",
			outOpMid, outScMid, inOpMid, inScMid, pulseMid)
	}

	kinds := []kubaiMotionKind{
		kubaiMotionSparkles, kubaiMotionBrain, kubaiMotionTerminal, kubaiMotionRadar,
		kubaiMotionPencilLine, kubaiMotionFlask, kubaiMotionGlobe,
		kubaiMotionHurricane, kubaiMotionBellRing, kubaiMotionHourglass,
		kubaiMotionListChecks, kubaiMotionListTodo, kubaiMotionLoader,
		kubaiMotionCircleCheck, kubaiMotionCircleAlert, kubaiMotionCirclePause,
	}
	tt := ui.NewTester(func() {
		ui.Row().Style(style.Wrap(true), style.Gap(6), style.Padding(8)).Children(func() {
			for i, kind := range kinds {
				el := ui.Box().Key(fmt.Sprintf("km-%d", i)).Style(style.Width(22), style.Height(22))
				el.Draw(func(pt *ui.Painter, r ui.Rect) {
					paintKubaiMotionIcon(pt, kind, r, 1.25, fd, 1.0, true)
				})
			}
			orbitalStatusNode("plan-active", 16, true, false, fireflyDark)
			orbitalStatusNode("plan-done", 16, false, true, nebulaDark)
			orbitalStatusNode("plan-idle", 13, false, false, nebulaLight)
		})
	}, 480, 180)
	tt.Frame()
	if _, scheduled := tt.NextTimer(); !tt.FrameRequested() && !scheduled {
		t.Fatal("expected active orbitalStatusNode to schedule another frame")
	}
	tt.SetPreferences(ui.Preferences{ReduceMotion: true})
	tt.Advance(2 * time.Second / 30)
	if _, scheduled := tt.NextTimer(); tt.FrameRequested() || scheduled {
		t.Fatal("expected ReduceMotion orbitalStatusNode to settle to 0 FPS")
	}
}

func TestSendMessageTrajectoryLaunchAndSettle(t *testing.T) {
	// 1. Verify straight vertical trajectory connects composer top-right -> destination bubble bottom-right cleanly inside convW.
	origin := ui.Rect{X: 40, Y: 540, W: 700, H: 60}
	target := ui.Rect{X: 460, Y: 380, W: 280, H: 44}
	p0, p1, p2 := evalSendTrajectory(origin, target, 780)
	sx, sy := quadBezierPoint(p0, p1, p2, 0)
	mx, my := quadBezierPoint(p0, p1, p2, 0.5)
	ex, ey := quadBezierPoint(p0, p1, p2, 1)
	if sx < origin.X || sx > origin.X+origin.W || sy < origin.Y || sy > origin.Y+origin.H {
		t.Fatalf("expected trajectory start (%.1f, %.1f) inside origin rect %+v", sx, sy, origin)
	}
	if sx != mx || mx != ex || p0[0] != p1[0] || p1[0] != p2[0] {
		t.Fatalf("expected strictly straight vertical trajectory X, got p0=%v p1=%v p2=%v", p0, p1, p2)
	}
	if ex <= target.X+target.W*0.5 || ex >= target.X+target.W {
		t.Fatalf("expected right-aligned trajectory X=%.1f within bubble right half [%v,%v]", ex, target.X+target.W*0.5, target.X+target.W)
	}
	wantEY := target.Y + target.H
	if ey != wantEY || !(sy > my && my > ey) {
		t.Fatalf("expected strictly upward Y trajectory ending at bubble bottom %.1f, got sy=%.1f my=%.1f ey=%.1f", wantEY, sy, my, ey)
	}
	if p1[0] < 20 || p1[0] > 760 {
		t.Fatalf("expected control point X=%.1f clamped inside viewport", p1[0])
	}

	// 2. Verify full desktop composer send captures originRect, launches curved trajectory,
	//    tracks destination bubble targetRect, and settles cleanly to 0 FPS.
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)
	v := s.session(s.selected)
	v.timelineLoaded = true

	tt, viewContext := newUITesterWithContext(s.view, 1180, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if v.composerInputRect.W <= 0 || v.composerInputRect.H <= 0 {
		t.Fatalf("expected composerInputRect to be recorded after layout, got %+v", v.composerInputRect)
	}

	viewContext.Post(func() {
		v.setDraft("测试从输入框飞向消息位置的轨迹动画")
		s.send(s.selected)
	})
	tt.Frame()
	if !v.sentMessage.hasOrigin || v.sentMessage.originRect.W <= 0 {
		t.Fatalf("expected send to capture real composer originRect, got %+v", v.sentMessage)
	}

	tt.Advance(80 * time.Millisecond)
	if !v.sentMessage.hasTarget || v.sentMessage.targetRect.W <= 0 {
		t.Fatalf("expected destination bubble targetRect to be captured during flight, got %+v", v.sentMessage)
	}
	if v.sentMessage.liveProg <= 0 || v.sentMessage.liveProg >= 1 {
		t.Fatalf("expected mid-flight progress in (0,1), got %.3f", v.sentMessage.liveProg)
	}
	if !tt.FrameRequested() {
		t.Fatalf("expected trajectory animation to request frames while airborne")
	}

	// Advance past messageLaunchDuration -> trajectory clears and settles strictly to 0 FPS.
	tt.Advance(500 * time.Millisecond)
	if !v.sentMessage.acceptedAt.IsZero() {
		t.Fatalf("expected sentMessage trajectory to clear after duration, acceptedAt=%v", v.sentMessage.acceptedAt)
	}

	// 3. Verify sendNewSession preserves newComposerInputRect onto the newly created thread.
	viewContext.Post(func() {
		s.newRuntime = "codex"
		s.rxInit().newRuntime.Set(s.newRuntime)
		s.setComposingNew(true)
	})
	tt.Frame()
	tt.Frame()
	if s.newComposerInputRect.W <= 0 || s.newComposerInputRect.H <= 0 {
		t.Fatalf("expected newComposerInputRect to be recorded, got %+v", s.newComposerInputRect)
	}
	viewContext.Post(func() {
		s.setNewComposerDraft("新建会话的首条轨迹消息")
		s.sendNewSession()
	})
	tt.Frame()
	if s.composingNew {
		t.Fatalf("expected sendNewSession to transition into new thread")
	}
	nv := s.session(s.selected)
	if !nv.sentMessage.hasOrigin || nv.sentMessage.originRect != s.newComposerInputRect {
		t.Fatalf("expected new session launch to carry newComposerInputRect %+v, got %+v", s.newComposerInputRect, nv.sentMessage.originRect)
	}
}

func TestCoalesceConsecutiveSameFileEdits(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	now := time.Now().UTC()

	mkEdit := func(seq int64, id, path, oldStr, newStr, status string) domain.Entry {
		return domain.Entry{
			Seq:       seq,
			ID:        id,
			RunID:     "run-1",
			Kind:      "tool",
			Title:     "edit_file",
			Status:    status,
			StartedAt: now.Add(time.Duration(seq) * time.Second),
			EndedAt:   now.Add(time.Duration(seq)*time.Second + 300*time.Millisecond),
			Text: fmt.Sprintf(`{"Path":%q,"Target":%q,"Replacement":%q}`,
				path, oldStr, newStr),
		}
	}

	history := []domain.Entry{
		{Seq: 1, ID: "in-1", RunID: "run-1", Kind: "input", Title: "User", Text: "Refactor codex & status"},
		mkEdit(2, "ed-c1", "/repo/internal/agent/codex.go", "oldA", "newA1\nnewA2", "completed"),
		mkEdit(3, "ed-c2", "/repo/internal/agent/codex.go", "oldB", "newB1\nnewB2\nnewB3", "completed"),
		mkEdit(4, "ed-c3", "/repo/internal/agent/codex.go", "oldC", "newC1", "completed"),
		mkEdit(5, "ed-c4", "/repo/internal/agent/codex.go", "oldD", "newD1\nnewD2", "completed"),
		mkEdit(6, "ed-c5", "/repo/internal/agent/codex.go", "oldE", "newE1", "completed"),
		mkEdit(7, "ed-c6", "/repo/internal/agent/codex.go", "oldF", "newF1\nnewF2", "completed"),
		mkEdit(8, "ed-s1", "/repo/internal/agent/status.go", "stOld1", "stNew1\nstNew2", "completed"),
		mkEdit(9, "ed-s2", "/repo/internal/agent/status.go", "stOld2", "stNew3", "completed"),
		mkEdit(10, "ed-s3-err", "/repo/internal/agent/status.go", "missing", "nope", "failed"),
		{Seq: 11, ID: "asst-1", RunID: "run-1", Kind: "assistant", Title: "Antigravity", Status: "completed", Text: "Done."},
	}
	s.snapshot.Runs = []domain.Run{{ID: "run-1", ThreadID: "thr-1", Kind: "agent", State: domain.Completed}}

	rows := s.buildTimelineRows("thr-1", history)
	var stepRows []timelineRow
	var collectSteps func(list []timelineRow)
	collectSteps = func(list []timelineRow) {
		for _, r := range list {
			if r.kind == timelineRowToolStep {
				stepRows = append(stepRows, r)
			}
			if len(r.folded) > 0 {
				collectSteps(r.folded)
			}
		}
	}
	collectSteps(rows)
	if len(stepRows) != 3 {
		t.Fatalf("expected 6 codex.go + 2 status.go + 1 failed status.go edits to coalesce into 3 rows, got %d", len(stepRows))
	}
	if len(stepRows[0].tools) != 6 {
		t.Fatalf("expected first row (codex.go) to contain 6 merged edits, got %d", len(stepRows[0].tools))
	}
	if len(stepRows[1].tools) != 2 {
		t.Fatalf("expected second row (status.go) to contain 2 merged edits, got %d", len(stepRows[1].tools))
	}
	if len(stepRows[2].tools) != 1 || stepRows[2].tools[0].ID != "ed-s3-err" {
		t.Fatalf("expected failed edit to remain separate, got %+v", stepRows[2].tools)
	}

	// Verify inline diff merges all 6 codex.go edits into ONE unified inlineDiffFile card with ··· separators.
	diffFiles := parseEditEntriesForInlineDiff(stepRows[0].tools, "")
	if len(diffFiles) != 1 {
		t.Fatalf("expected 1 unified inlineDiffFile card for codex.go, got %d", len(diffFiles))
	}
	if diffFiles[0].Added != 11 || diffFiles[0].Removed != 6 {
		t.Fatalf("expected summed diff stats +11 -6 for codex.go, got +%d -%d", diffFiles[0].Added, diffFiles[0].Removed)
	}
	metaSeps := 0
	for _, l := range diffFiles[0].Lines {
		if l.Kind == diffLineMeta && strings.Contains(l.Text, "···") {
			metaSeps++
		}
	}
	if metaSeps != 5 {
		t.Fatalf("expected 5 hunk separators between 6 merged edits, got %d", metaSeps)
	}

	// Verify live rendering uses stable stepKey (tools[0].ID) and stays expanded as edit #7 arrives.
	v := s.session(s.selected)
	v.timelineLoaded = true
	v.history = history
	v.setExpanded("ed-c1", true)

	p := resolvePalette("spring-missive", true, ui.Preferences{})
	step := ui.NewSignalFunc(stepRows[0], nil)
	tt, viewContext := newUITesterWithContext(func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(8)).Children(func() {
			ui.Dynamic(func() {
				row := step.Get()
				s.v1StepRow(p, v, &row)
			})
		})
	}, 760, 480)
	tt.Frame()
	joined := strings.Join(tt.Texts(), " | ")
	if !strings.Contains(joined, "· 6 次修改") {
		t.Fatalf("expected expanded merged edit row to show '· 6 次修改', texts=%q", joined)
	}
	next := step.Peek()
	next.tools = append(next.tools, mkEdit(12, "ed-c7", "/repo/internal/agent/codex.go", "oldG", "newG1", "completed"))
	viewContext.Post(func() { step.Set(next) })
	tt.Frame()
	joined2 := strings.Join(tt.Texts(), " | ")
	if !strings.Contains(joined2, "· 7 次修改") {
		t.Fatalf("expected growing merged edit row to stay expanded and update to '· 7 次修改', texts=%q", joined2)
	}
}

func TestIndentedTraceSegmentAndToolGroupDoNotClipRightMeta(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	v := s.session(s.selected)
	now := time.Now().UTC()

	editEntry := domain.Entry{
		ID:        "ed-seg-1",
		RunID:     "run-seg",
		Kind:      "tool",
		Title:     "edit_file",
		Status:    "completed",
		StartedAt: now.Add(-1300 * time.Millisecond),
		EndedAt:   now,
		Text:      `{"Path":"D:/code/Akivili/internal/domain/registry.go","Target":"a","Replacement":"b"}`,
	}
	readEntry := domain.Entry{
		ID:          "rd-seg-1",
		RunID:       "run-seg",
		Kind:        "tool",
		Title:       "read_file",
		Status:      "completed",
		OutputLines: 289,
		StartedAt:   now.Add(-3400 * time.Millisecond),
		EndedAt:     now,
		Text:        `{"Path":"D:/code/Akivili/internal/domain/providers_test.go"}` + "\n" + strings.Repeat("line\n", 289),
	}
	stepModel := timelineRow{
		key:   "step-ed-seg-1",
		kind:  timelineRowToolStep,
		runID: "run-seg",
		tools: []domain.Entry{editEntry},
	}
	groupModel := timelineRow{
		key:   "grp-seg-1",
		kind:  timelineRowToolGroup,
		runID: "run-seg",
		tools: []domain.Entry{readEntry},
	}

	p := resolvePalette("spring-missive", false, ui.Preferences{})
	th, _ := s.current()
	const containerW float32 = 720

	tt := ui.NewTester(func() {
		ui.Column().Style(style.Width(containerW), style.Overflow(style.Clip)).Children(func() {
			s.renderTimelineListRow(p, th, v, timelineListRow{
				kind:      timelineListContent,
				key:       stepModel.key,
				model:     &stepModel,
				inSegment: true,
			})
			s.renderTimelineListRow(p, th, v, timelineListRow{
				kind:      timelineListTool,
				key:       groupModel.key + "/tool/rd-seg-1",
				model:     &groupModel,
				toolIndex: 0,
				inSegment: true,
			})
		})
	}, containerW, 320)
	tt.Frame()

	for _, want := range []string{"1.3s", "3.4s", "289 行"} {
		rect, ok := tt.Find(want)
		if !ok {
			t.Fatalf("missing expected right-aligned metadata %q in texts=%v", want, tt.Texts())
		}
		rightEdge := rect.X + rect.W
		if rightEdge > containerW+0.5 {
			t.Fatalf("right-aligned metadata %q overflows container right edge: rect=(x=%.1f w=%.1f right=%.1f) > containerW=%.1f",
				want, rect.X, rect.W, rightEdge, containerW)
		}
	}
}
