package ui

import (
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/ui"
)

func TestActiveRunSpinnersAndIconsArePaintOnly(t *testing.T) {
	s := demoDesktop()
	builds := 0
	tt := ui.NewTester(func(c *ui.Context) {
		builds++
		_, p := s.applyTheme(c)
		ui.Row(c).Gap(8).Children(func() {
			v1SpinningLoaderIcon(c, "spin-test", 14, p.RunAccent, false)
			v1LiveStepIcon(c, "step-test", kubai.Brain(), 14, p.RunAccent, false)
			v1SubagentAvatar(c, p, "sub-test", "codex", subagentInfo{IsRunning: true}, 24, false)
			paintSpinningIcon(c, "custom-spin", kubai.LoaderCircle(), 14, 14, p.TextMuted, time.Second, false)
		})
	}, 400, 120)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	baseBuilds := builds

	// Paint-only indicators must drive MyGo repaintParts (0 extra view builds!)
	// instead of pinning rt.animating=true at 120-500Hz full view rebuilds.
	tt.Advance(500 * time.Millisecond)
	if builds != baseBuilds {
		t.Fatalf("expected 0 extra view builds from paint-only active indicators, got +%d (base=%d now=%d)", builds-baseBuilds, baseBuilds, builds)
	}
}

func TestLiveShimmerPacesRebuildsAndSleepsDuringRest(t *testing.T) {
	s := demoDesktop()
	builds := 0
	tt := ui.NewTester(func(c *ui.Context) {
		builds++
		_, p := s.applyTheme(c)
		ui.Box(c).Children(func() {
			liveText(c, "live-lbl", "正在测试", true, false).FontSize(12.5).TextColor(p.Text)
		})
	}, 320, 80)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	// Let the 280ms fade-in settle first.
	tt.Advance(400 * time.Millisecond)

	startBuilds := builds
	tt.Advance(liveShimmerPeriod) // one full 2.4s cycle (1.488s sweep + 0.912s rest)
	cycleBuilds := builds - startBuilds

	// Previously c.AnimationFrame() rebuilt ~144-1200 times per 2.4s cycle depending on
	// display Hz (240-500Hz). With 30 FPS c.After + rest sleep, a full 2.4s cycle must
	// stay around ~45-55 builds and strictly well below 60 FPS continuous (144).
	if cycleBuilds <= 0 || cycleBuilds > 70 {
		t.Fatalf("liveText rebuilds over 1 full 2.4s cycle = %d, expected paced ~45..60 (<= 70)", cycleBuilds)
	}
}

func TestFollowSnapshotDelayPacesBackgroundAndScrolling(t *testing.T) {
	// Urgent foreground events (RunFinished / Approval) stay immediate even while scrolling.
	if got := followSnapshotDelay(true, false, true, false, true, true); got > 16*time.Millisecond {
		t.Fatalf("urgent foreground event delay = %v, want <= 16ms", got)
	}
	// Foreground live streaming coalesces beyond old 8ms (125Hz) and backs off during scroll.
	fgIdle := followSnapshotDelay(true, false, true, false, false, false)
	fgScroll := followSnapshotDelay(true, false, true, false, false, true)
	if fgIdle < 20*time.Millisecond || fgScroll <= fgIdle {
		t.Fatalf("unexpected foreground live delays: idle=%v scroll=%v", fgIdle, fgScroll)
	}
	// Background-only churn backs off strongly so 4+ background runs don't hitch scrolling.
	bgIdle := followSnapshotDelay(false, false, true, false, false, false)
	bgScroll := followSnapshotDelay(false, false, true, false, false, true)
	if bgIdle < 150*time.Millisecond || bgScroll < 300*time.Millisecond {
		t.Fatalf("unexpected background-only delays: idle=%v scroll=%v", bgIdle, bgScroll)
	}
}

func TestComputeSessionStatsCachesAcrossStreamTextDeltas(t *testing.T) {
	s := demoDesktop()
	// simulate live window so cache path is active
	s.win = nil
	now := time.Now().UTC()
	th, _ := s.current()
	run := domain.Run{ID: "run-stream", ThreadID: th.ID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-5 * time.Second)}
	s.snapshot.Runs = []domain.Run{run}
	v := s.session(th.ID)
	v.merge([]domain.Entry{
		{Seq: 1, ID: "in-1", RunID: run.ID, Kind: "input", Text: "hi"},
		{Seq: 2, ID: "asst-1", RunID: run.ID, Kind: "assistant", Status: "inProgress", Text: "hello"},
	}, false)
	revBefore := v.historyRevision

	// Stream text-only append should mark onlyStreamTextChangedSince(revBefore) == true.
	v.merge([]domain.Entry{
		{Seq: 2, ID: "asst-1", RunID: run.ID, Kind: "assistant", Status: "inProgress", Text: "hello world"},
	}, false)
	if !v.onlyStreamTextChangedSince(revBefore) {
		t.Fatalf("expected onlyStreamTextChangedSince(%d) to be true after streaming text append (rev=%d)", revBefore, v.historyRevision)
	}
}
