package ui

import (
	"fmt"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"kephal/internal/domain"
)

func TestLongMarkdownScrollKeepsExtentAndRestoresContent(t *testing.T) {
	s := demoDesktop()
	thread, _ := s.thread(s.selected)
	v := s.session(thread.ID)
	var source strings.Builder
	for i := range 120 {
		fmt.Fprintf(&source, "### Heading %03d\n\nParagraph %03d contains enough text to wrap across several lines when the transcript window becomes narrower.\n\n", i, i)
	}
	doc := source.String()
	tt := ui.NewTester(func() {
		s.watchTimelineScroll(v)
		v.trackTimelineScroll(ui.ScrollView().Style(style.Width(style.Fill), style.Height(style.Fill))).Children(func() {
			s.chatMarkdown(thread, "long-message", doc, lmarkdown.MarkdownProps{})
		})
	}, 600, 360)
	tt.Advance(time.Second)
	maxY := v.timelineScroll.MaxY()
	if maxY < 4000 || !tt.HasText("Heading 000") || !tt.HasText("Heading 119") {
		t.Fatalf("the complete document was not laid out, scroll extent %.1f", maxY)
	}
	v.timelineScroll.ScrollTo(0, maxY-16)
	tt.Frame()
	tt.Advance(16 * time.Millisecond)
	tt.Frame()
	if tt.HasText("Heading 000") || !tt.HasText("Heading 119") || math.Abs(float64(v.timelineScroll.MaxY()-maxY)) > 1 {
		t.Fatalf("while moving, first=%v last=%v extent=%.1f want %.1f", tt.HasText("Heading 000"), tt.HasText("Heading 119"), v.timelineScroll.MaxY(), maxY)
	}
	// Cross several idle deadlines during a continuous gesture.
	for i := range 30 {
		v.timelineScroll.ScrollTo(0, maxY-16-float32(i%2)*2)
		tt.Frame()
		if tt.HasText("Heading 000") {
			t.Fatal("a pending timer restored offscreen blocks before scrolling stopped")
		}
	}
	tt.Advance(200 * time.Millisecond)
	tt.Frame()
	if !tt.HasText("Heading 000") || !tt.HasText("Heading 119") {
		t.Fatal("the full Markdown content did not return when scrolling stopped")
	}
	if err := tt.Click("Heading 119"); err != nil {
		t.Fatal(err)
	}
	tt.Command("selectAll")
	tt.Key(ui.Cmd|ui.Shift, ui.KeyC)
	if got := strings.TrimSpace(tt.Clipboard()); got != strings.TrimSpace(doc) {
		t.Fatalf("copying the full Markdown returned %d bytes, want %d", len(got), len(strings.TrimSpace(doc)))
	}
	tt.Resize(320, 360)
	tt.Frame()
	if v.timelineScroll.MaxY() <= maxY {
		t.Fatal("the narrower document reused stale block heights")
	}
}

func TestLongMarkdownCodeFoldSurvivesScrollingAndAppend(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "nebula"
	s.prefs.ReduceMotion = true
	thread, _ := s.thread(s.selected)
	v := s.session(thread.ID)
	doc := ui.NewSignal("~~~go\nconst retained = true\n~~~\n\n" +
		strings.Repeat("A paragraph well outside the code block, with enough text for the complete document to wrap.\n\n", 120))
	done := ui.NewSignal(true)
	tt := ui.NewTester(func() {
		s.watchTimelineScroll(v)
		ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill)).Children(func() {
			ui.ButtonBase().Label("Outside the message").Style(style.Height(25), style.Width(style.Fill))
			v.trackTimelineScroll(ui.ScrollView().Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill))).Children(func() {
				s.chatMarkdownStream(thread, "with-code", doc, done, lmarkdown.MarkdownProps{FullFeaturedCodeBlock: true}, false, thread.Worktree)
			})
		})
	}, 600, 360)
	toggle := s.tr("Toggle code block")
	tt.Advance(time.Second)
	if err := tt.Click(s.tr("Copy")); err != nil || tt.Clipboard() != "const retained = true\n" {
		t.Fatalf("copying the original code returned %q, err %v", tt.Clipboard(), err)
	}
	before := v.timelineScroll.MaxY()
	if err := tt.Click(toggle); err != nil {
		t.Fatal(err)
	}
	tt.Frame()
	folded := v.timelineScroll.MaxY()
	if folded >= before {
		t.Fatalf("fold did not change the document height: %.1f -> %.1f", before, folded)
	}
	if err := tt.Click("Outside the message"); err != nil {
		t.Fatal(err)
	}
	v.timelineScroll.ScrollTo(0, folded-10)
	tt.Frame()
	tt.Advance(16 * time.Millisecond)
	tt.Frame()
	if _, ok := tt.Find(toggle); ok {
		t.Fatal("the offscreen code was still mounted")
	}
	doc.Set(doc.Peek() + "\n### Appended content\n")
	tt.Advance(16 * time.Millisecond)
	tt.Frame()
	if !tt.HasText("Appended content") {
		t.Fatal("the appended heading was not displayed")
	}
	v.timelineScroll.ScrollTo(0, 0)
	tt.Frame()
	tt.Advance(200 * time.Millisecond)
	tt.Frame()
	restored := v.timelineScroll.MaxY()
	if err := tt.Click(toggle); err != nil {
		t.Fatal(err)
	}
	tt.Frame()
	if v.timelineScroll.MaxY() <= restored {
		t.Fatal("the returning code block lost its folded state")
	}
}

func TestLongMarkdownStreamingListKeepsTailAndScrollExtent(t *testing.T) {
	s := demoDesktop()
	thread, _ := s.thread(s.selected)
	v := s.session(thread.ID)
	s.prefs.ReduceMotion = false
	var items strings.Builder
	for i := range 150 {
		fmt.Fprintf(&items, "- Item %03d contains enough text to wrap inside a narrow transcript and preserve the whole list.\n", i)
	}
	doc := ui.NewSignal(items.String())
	done := ui.NewSignal(true)
	tt := ui.NewTester(func() {
		s.watchTimelineScroll(v)
		v.trackTimelineScroll(ui.ScrollView().Style(style.Width(style.Fill), style.Height(style.Fill))).Children(func() {
			s.chatMarkdownStream(thread, "streaming-list", doc, done, lmarkdown.MarkdownProps{}, false, thread.Worktree)
		})
	}, 420, 360)
	tt.Advance(time.Second)
	before := v.timelineScroll.MaxY()
	if before < 4000 || !tt.HasText("Item 000") || !tt.HasText("Item 149") {
		t.Fatalf("initial list layout has extent %.1f", before)
	}
	v.timelineScroll.ScrollTo(0, before)
	tt.Frame()
	tt.Advance(16 * time.Millisecond)
	tt.Frame()
	if !tt.HasText("Item 149") || math.Abs(float64(v.timelineScroll.MaxY()-before)) > 1 {
		t.Fatal("jumping to the last list item changed the scroll extent or hid the destination")
	}
	done.Set(false)
	tt.Frame()
	doc.Set(doc.Peek() + "- Tail from the live stream\n")
	tt.Frame()
	tt.Advance(time.Second)
	tt.Frame()
	if !tt.HasText("Tail from the live stream") || tt.HasText("Item 000") || v.timelineScroll.MaxY() <= before {
		t.Fatalf("streamed list tail=%v, offscreen first item=%v, extent %.1f -> %.1f", tt.HasText("Tail from the live stream"), tt.HasText("Item 000"), before, v.timelineScroll.MaxY())
	}
	done.Set(true)
	tt.Advance(time.Second)
	tt.Frame()
	if !tt.HasText("Item 000") || !tt.HasText("Tail from the live stream") {
		t.Fatal("the finished response lost part of its list")
	}
}

func TestTimelineUsageFollowsTheFinalAssistant(t *testing.T) {
	s := demoDesktop()
	runID := "usage-index-test"
	entries := []domain.Entry{
		{ID: "first", RunID: runID, Kind: "assistant", Text: "First"},
		{ID: "old-usage", RunID: runID, Kind: "usage", Text: "10"},
		{ID: "last", RunID: runID, Kind: "assistant", Text: "Last"},
		{ID: "new-usage", RunID: runID, Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{TotalTokens: 23})},
		{ID: "invalid", RunID: runID, Kind: "usage", Text: "invalid"},
	}
	footers := 0
	for _, row := range s.buildTimelineRows(s.selected, entries) {
		if row.usage != nil {
			footers++
			if row.entry.ID != "last" || row.usage.TotalTokens != 23 {
				t.Fatalf("unexpected usage footer on %q: %+v", row.entry.ID, *row.usage)
			}
		}
	}
	if footers != 1 {
		t.Fatalf("got %d usage footers, want one", footers)
	}
}
