package ui

import (
	"bytes"
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestActiveRunSpinnersAndIconsArePaintOnly(t *testing.T) {
	s := demoDesktop()
	builds := 0
	tt := ui.NewTester(func() {
		builds++
		_, p := s.applyTheme()
		ui.Row().Style(style.Gap(8)).Children(func() {
			v1SpinningLoaderIcon("spin-test", 14, p.RunAccent, false)
			v1LiveStepIcon("step-test", kubai.Brain(), 14, p.RunAccent, false)
			v1SubagentAvatar(p, "sub-test", "codex", subagentInfo{IsRunning: true}, 24, false)
			paintSpinningIcon("custom-spin", kubai.LoaderCircle(), 14, 14, p.TextMuted, time.Second, false)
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
	var now func() time.Time
	tt := ui.NewTesterWith(func() {
		builds++
		now = ui.Current().Now
		_, p := s.applyTheme()
		ui.Box().Children(func() {
			liveText("live-lbl", "正在测试", true, false).Style(style.FontSize(12.5), style.TextColor(p.Text))
		})
	}, 320, 80, ui.TesterOptions{Now: time.Unix(0, 0)})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	// Let the 280ms fade-in settle first.
	tt.Advance(400 * time.Millisecond)

	startBuilds, startFrames := builds, tt.Stats().Frames
	tt.Advance(liveShimmerPeriod) // one full 2.4s cycle (1.488s sweep + 0.912s rest)
	if cycleFrames := tt.Stats().Frames - startFrames; cycleFrames < 85 || cycleFrames > 95 {
		t.Fatalf("liveText rendered %d frames per cycle, expected a display-paced sweep with the 60 Hz test clock", cycleFrames)
	}
	if builds != startBuilds {
		t.Fatalf("shimmer rebuilt the view %d times", builds-startBuilds)
	}

	// The mask is stationary during the rest, and the sweep resumes after it.
	toRest := 0.8 - liveShimmerPhaseAt(now())
	if toRest < 0 {
		toRest++
	}
	tt.Advance(time.Duration(float64(toRest) * float64(liveShimmerPeriod)))
	restFrames, restImage := tt.Stats().Frames, tt.Image()
	tt.Advance(250 * time.Millisecond)
	if tt.Stats().Frames != restFrames || !bytes.Equal(restImage.Pix, tt.Image().Pix) {
		t.Fatal("shimmer must sleep through the rest phase")
	}
	tt.Advance(900 * time.Millisecond)
	if bytes.Equal(restImage.Pix, tt.Image().Pix) {
		t.Fatal("expected the next sweep to change the rendered mask")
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

	// Appending assistant text keeps the existing timeline structure.
	v.merge([]domain.Entry{
		{Seq: 2, ID: "asst-1", RunID: run.ID, Kind: "assistant", Status: "inProgress", Text: "hello world"},
	}, false)
	if !v.onlyStreamContentChangedSince(revBefore) {
		t.Fatalf("expected a content-only update since revision %d, got revision %d", revBefore, v.historyRevision)
	}
}
