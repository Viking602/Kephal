package terminal

import (
	"context"
	"encoding/base64"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
)

func b64Std(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }
func b64Raw(s string) string { return base64.RawStdEncoding.EncodeToString([]byte(s)) }

func TestOSC7501QueryAndTmuxPassthrough(t *testing.T) {
	const want = "\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\"
	cases := []struct {
		name  string
		input string
	}{
		{"BEL", "\x1b]7501;?\x07"},
		{"ST", "\x1b]7501;?\x1b\\"},
		{"tmux passthrough", "\x1bPtmux;\x1b\x1b]7501;?\x1b\x1b\\\x1b\\"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := newScreen(Size{Cols: 40, Rows: 5})
			var got []byte
			for i := 0; i < len(tc.input); i++ {
				got = append(got, s.parser.feed(s, []byte(tc.input[i:i+1]))...)
			}
			if string(got) != want {
				t.Fatalf("query reply = %q, want %q", got, want)
			}
			if gotStatuses := s.programStatus.snapshot(); len(gotStatuses) != 0 {
				t.Fatalf("query should not store status records: %+v", gotStatuses)
			}
		})
	}
}

func TestOSC7501ParseStatesKindsBase64AndReplacement(t *testing.T) {
	s := newScreen(Size{Cols: 80, Rows: 24})
	s.rev = 1

	// Spec worked example: blocked permission with unpadded base64 msg.
	msg := "Apply 3 to add, 1 to change, 0 to destroy?"
	seq := fmt.Sprintf("\x1b]7501;state=blocked:kind=permission:app=terraform:progress=40:title=%s:msg=%s:future_key=ignored\x1b\\",
		b64Std("Plan Review · 计划确认"), b64Raw(msg))
	if reply := s.parser.feed(s, []byte(seq)); len(reply) != 0 {
		t.Fatalf("unexpected reply for status report: %q", reply)
	}
	got := s.programStatus.snapshot()
	if len(got) != 1 {
		t.Fatalf("records = %d, want 1", len(got))
	}
	r := got[0]
	if r.ID != "" || r.State != ProgramStateBlocked || r.Kind != ProgramBlockPermission || r.App != "terraform" ||
		r.Progress == nil || *r.Progress != 40 || r.Title != "Plan Review · 计划确认" || r.Message != msg {
		t.Fatalf("unexpected parsed record: %+v", r)
	}
	if s.statusRev != 1 {
		t.Fatalf("statusRev = %d, want 1", s.statusRev)
	}

	// Duplicate keys: last value wins. Complete replacement clears omitted optional fields.
	s.rev = 2
	seq2 := "\x1b]7501;state=working:state=done:app=old:app=cargo:kind=auth:progress=80\x07"
	s.parser.feed(s, []byte(seq2))
	got = s.programStatus.snapshot()
	if len(got) != 1 {
		t.Fatalf("records = %d, want 1", len(got))
	}
	r = got[0]
	if r.State != ProgramStateDone || r.App != "cargo" || r.Kind != "" || r.Progress != nil || r.Title != "" || r.Message != "" {
		t.Fatalf("replacement/dup-key semantics mismatch: %+v", r)
	}

	// Progress = -1 means indeterminate on working; unknown kind on blocked degrades gracefully.
	s.rev = 3
	s.parser.feed(s, []byte("\x1b]7501;state=blocked:kind=future_kind:progress=-1\x1b\\"))
	got = s.programStatus.snapshot()
	if len(got) != 1 || got[0].State != ProgramStateBlocked || got[0].Kind != "" || got[0].Progress != nil {
		t.Fatalf("indeterminate/unknown-kind mismatch: %+v", got)
	}
}

func TestOSC7501ValidationLimitsAndAtomicDiscard(t *testing.T) {
	s := newScreen(Size{Cols: 80, Rows: 24})
	s.rev = 1
	s.parser.feed(s, []byte("\x1b]7501;state=working:app=seed\x07"))

	tooLongTitle := b64Std(strings.Repeat("a", osc7501MaxTitleDecoded+1))
	tooLongMsg := b64Std(strings.Repeat("b", osc7501MaxMsgDecoded+1))
	tooDeepID := "a/b/c/d/e/f/g/h/i"
	tooLongSegID := strings.Repeat("x", osc7501MaxIDSegmentLen+1)
	tooLongID := strings.Repeat("a", 30) + "/" + strings.Repeat("b", 30) + "/" + strings.Repeat("c", 30) + "/" + strings.Repeat("d", 30) + "/" + strings.Repeat("e", 10)
	// Build a sequence that exceeds 4096 bytes total using unknown filler key.
	over4096 := "\x1b]7501;state=done:x=" + strings.Repeat("z", 4080) + "\x1b\\"

	invalid := []struct {
		name string
		seq  string
	}{
		{"empty value", "\x1b]7501;\x07"},
		{"missing state", "\x1b]7501;app=claude\x07"},
		{"unknown state", "\x1b]7501;state=running\x07"},
		{"malformed pair", "\x1b]7501;state=working:novalue\x07"},
		{"trailing colon", "\x1b]7501;state=working:\x07"},
		{"leading colon", "\x1b]7501;:state=working\x07"},
		{"empty key", "\x1b]7501;state=working:=foo\x07"},
		{"progress > 100", "\x1b]7501;state=working:progress=101\x07"},
		{"progress < -1", "\x1b]7501;state=working:progress=-2\x07"},
		{"progress non-numeric", "\x1b]7501;state=working:progress=50%\x07"},
		{"progress plus sign", "\x1b]7501;state=working:progress=+10\x07"},
		{"app too long", "\x1b]7501;state=working:app=" + strings.Repeat("a", 33) + "\x07"},
		{"app invalid char", "\x1b]7501;state=working:app=bad/app\x07"},
		{"app empty", "\x1b]7501;state=working:app=\x07"},
		{"id empty", "\x1b]7501;state=working:id=\x07"},
		{"id leading slash", "\x1b]7501;state=working:id=/build\x07"},
		{"id trailing slash", "\x1b]7501;state=working:id=build/\x07"},
		{"id double slash", "\x1b]7501;state=working:id=build//test\x07"},
		{"id depth > 8", "\x1b]7501;state=working:id=" + tooDeepID + "\x07"},
		{"id segment > 32", "\x1b]7501;state=working:id=" + tooLongSegID + "\x07"},
		{"id total > 128", "\x1b]7501;state=working:id=" + tooLongID + "\x07"},
		{"id invalid char", "\x1b]7501;state=working:id=build/my task\x07"},
		{"title bad base64", "\x1b]7501;state=working:title=not_valid!\x07"},
		{"title bad padding", "\x1b]7501;state=working:title=YQ=\x07"},
		{"title > 192 decoded", "\x1b]7501;state=working:title=" + tooLongTitle + "\x07"},
		{"msg > 2048 decoded", "\x1b]7501;state=working:msg=" + tooLongMsg + "\x07"},
		{"msg invalid utf8", "\x1b]7501;state=working:msg=" + base64.StdEncoding.EncodeToString([]byte{0xff, 0xfe}) + "\x07"},
		{"msg contains newline (C0)", "\x1b]7501;state=working:msg=" + b64Std("line1\nline2") + "\x07"},
		{"msg contains tab (C0)", "\x1b]7501;state=working:msg=" + b64Std("a\tb") + "\x07"},
		{"msg contains DEL", "\x1b]7501;state=working:msg=" + b64Std("a\x7fb") + "\x07"},
		{"msg contains C1", "\x1b]7501;state=working:msg=" + b64Std("a\u009bb") + "\x07"},
		{"sequence > 4096 bytes", over4096},
	}

	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			s.rev++
			prevRev := s.statusRev
			s.parser.feed(s, []byte(tc.seq))
			if s.statusRev != prevRev {
				t.Fatalf("invalid sequence %q mutated statusRev (%d -> %d)", tc.name, prevRev, s.statusRev)
			}
			got := s.programStatus.snapshot()
			if len(got) != 1 || got[0].App != "seed" {
				t.Fatalf("invalid sequence %q corrupted existing store: %+v", tc.name, got)
			}
		})
	}

	// Verify exact boundary: 4096-byte sequence with 192-byte title and 2048-byte msg is accepted.
	exactTitle := strings.Repeat("T", osc7501MaxTitleDecoded)
	exactMsg := strings.Repeat("M", osc7501MaxMsgDecoded)
	s.rev++
	validBoundary := fmt.Sprintf("\x1b]7501;state=working:id=a/b/c/d/e/f/g/h:app=%s:title=%s:msg=%s\x1b\\",
		strings.Repeat("a", 32), b64Std(exactTitle), b64Std(exactMsg))
	if len(validBoundary) > osc7501MaxSequenceBytes {
		t.Fatalf("test boundary sequence unexpectedly exceeded 4096 bytes: %d", len(validBoundary))
	}
	s.parser.feed(s, []byte(validBoundary))
	got := s.programStatus.snapshot()
	if len(got) != 2 {
		t.Fatalf("expected boundary record to be stored, got %d records", len(got))
	}
}

func TestOSC7501HierarchyClearEvictionAndLifecycle(t *testing.T) {
	s := newScreen(Size{Cols: 80, Rows: 24})
	s.rev = 1
	s.parser.feed(s, []byte(
		"\x1b]7501;state=working:app=make\x07"+
			"\x1b]7501;state=working:id=build:progress=20\x07"+
			"\x1b]7501;state=blocked:id=build/tests:kind=question\x07"+
			"\x1b]7501;state=done:id=build/tests/unit\x07"+
			"\x1b]7501;state=error:id=build2\x07",
	))
	if len(s.programStatus.snapshot()) != 5 {
		t.Fatalf("expected 5 records, got %d", len(s.programStatus.snapshot()))
	}

	// Primary status priority: blocked > error > working > done > idle.
	primary := SelectPrimaryProgramStatus(s.programStatus.snapshot())
	if primary == nil || primary.ID != "build/tests" || primary.State != ProgramStateBlocked {
		t.Fatalf("primary = %+v, want blocked build/tests", primary)
	}

	// Clear id=build removes build, build/tests, build/tests/unit, leaving root and sibling build2.
	s.rev = 2
	s.parser.feed(s, []byte("\x1b]7501;state=clear:id=build\x1b\\"))
	got := s.programStatus.snapshot()
	if len(got) != 2 || got[0].ID != "" || got[1].ID != "build2" {
		t.Fatalf("after scoped clear got %+v", got)
	}

	// OSC 133;A prunes ephemeral (root working) while keeping settled (build2 error).
	s.rev = 3
	s.parser.feed(s, []byte("\x1b]133;A\x07"))
	got = s.programStatus.snapshot()
	if len(got) != 1 || got[0].ID != "build2" || got[0].State != ProgramStateError {
		t.Fatalf("after OSC 133;A got %+v", got)
	}

	// OSC 133;D;0 also prunes ephemeral blocked state while keeping done/idle/error.
	s.rev = 4
	s.parser.feed(s, []byte("\x1b]7501;state=blocked:id=prompt:kind=auth\x07\x1b]7501;state=idle:id=shell\x07\x1b]133;D;0\x1b\\"))
	got = s.programStatus.snapshot()
	if len(got) != 2 || got[0].ID != "build2" || got[1].ID != "shell" {
		t.Fatalf("after OSC 133;D got %+v", got)
	}

	// RIS (ESC c) clears all records including settled ones.
	s.rev = 5
	s.parser.feed(s, []byte("\x1bc"))
	if len(s.programStatus.snapshot()) != 0 {
		t.Fatalf("after RIS expected empty store, got %+v", s.programStatus.snapshot())
	}

	// Cap eviction: inserting > maxProgramStatusRecords evicts least recently updated.
	for i := 0; i < maxProgramStatusRecords+10; i++ {
		s.rev++
		s.parser.feed(s, []byte(fmt.Sprintf("\x1b]7501;state=working:id=job-%03d\x07", i)))
	}
	got = s.programStatus.snapshot()
	if len(got) != maxProgramStatusRecords {
		t.Fatalf("store len = %d, want cap %d", len(got), maxProgramStatusRecords)
	}
	for _, r := range got {
		if r.ID == "job-000" {
			t.Fatal("oldest record job-000 was not evicted")
		}
	}

	// Global clear without id wipes entire store.
	s.rev++
	s.parser.feed(s, []byte("\x1b]7501;state=clear\x07"))
	if len(s.programStatus.snapshot()) != 0 {
		t.Fatalf("expected empty store after global clear, got %d", len(s.programStatus.snapshot()))
	}
}

func TestOSC7501SessionFrameAndStreamDeltaSync(t *testing.T) {
	s := &Session{
		panes:   map[int]*pane{1: {id: 1, screen: newScreen(Size{Cols: 40, Rows: 5})}},
		layout:  &Layout{Pane: 1},
		active:  1,
		changed: make(chan struct{}),
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	// 1. Emit OSC 7501 status.
	s.mu.Lock()
	p := s.panes[1]
	p.screen.rev = s.seq + 1
	p.screen.parser.feed(p.screen, []byte("\x1b]7501;state=working:progress=65:app=claude:title="+b64Std("Editing")+"\x1b\\"))
	s.notify()
	s.mu.Unlock()

	if primary := s.PrimaryProgramStatus(); primary == nil || primary.State != ProgramStateWorking || primary.Progress == nil || *primary.Progress != 65 {
		t.Fatalf("PrimaryProgramStatus = %+v", primary)
	}

	f1, err := s.NextFrame(ctx, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(f1.Panes) != 1 || !f1.Panes[0].ProgramStatusChanged || len(f1.Panes[0].ProgramStatuses) != 1 {
		t.Fatalf("initial frame missing OSC 7501 status: %+v", f1.Panes)
	}

	// Verify JSON StreamReader round-trip preserves ProgramStatusChanged and ProgramStatuses.
	var sr StreamReader
	var roundTripped *Frame
	if err := f1.WriteUpdates(func(v any) error {
		raw, err := json.Marshal(v)
		if err != nil {
			return err
		}
		frame, err := sr.Read(raw)
		if err != nil {
			return err
		}
		if frame != nil {
			roundTripped = frame
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if roundTripped == nil || len(roundTripped.Panes) != 1 || !roundTripped.Panes[0].ProgramStatusChanged ||
		len(roundTripped.Panes[0].ProgramStatuses) != 1 || roundTripped.Panes[0].ProgramStatuses[0].Title != "Editing" {
		t.Fatalf("stream round-trip lost OSC 7501 status: %+v", roundTripped)
	}

	// 2. Ordinary output frame should NOT resend ProgramStatuses (ProgramStatusChanged == false).
	s.mu.Lock()
	p.screen.rev = s.seq + 1
	p.screen.parser.feed(p.screen, []byte("plain output\r\n"))
	s.notify()
	s.mu.Unlock()

	f2, err := s.NextFrame(ctx, f1.Sequence)
	if err != nil {
		t.Fatal(err)
	}
	if len(f2.Panes) != 1 || f2.Panes[0].ProgramStatusChanged || len(f2.Panes[0].ProgramStatuses) != 0 {
		t.Fatalf("text-only delta frame unexpectedly carried status payload: %+v", f2.Panes[0])
	}

	// 3. Clearing status emits ProgramStatusChanged=true with empty slice.
	s.mu.Lock()
	p.screen.rev = s.seq + 1
	p.screen.parser.feed(p.screen, []byte("\x1b]7501;state=clear\x07"))
	s.notify()
	s.mu.Unlock()

	f3, err := s.NextFrame(ctx, f2.Sequence)
	if err != nil {
		t.Fatal(err)
	}
	if len(f3.Panes) != 1 || !f3.Panes[0].ProgramStatusChanged || len(f3.Panes[0].ProgramStatuses) != 0 {
		t.Fatalf("clear frame did not signal empty status update: %+v", f3.Panes[0])
	}
}
