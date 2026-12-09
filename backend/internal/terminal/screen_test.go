package terminal

import (
	"bytes"
	"context"
	"encoding/base64"
	"fmt"
	"image"
	"image/color"
	"reflect"
	"strings"
	"testing"
	"time"
	"unsafe"
)

func TestSynchronizedOutputCoalescesFrame(t *testing.T) {
	s := &Session{
		panes:   map[int]*pane{1: {id: 1, screen: newScreen(Size{Cols: 40, Rows: 5})}},
		layout:  &Layout{Pane: 1},
		active:  1,
		changed: make(chan struct{}),
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	s.mu.Lock()
	p := s.panes[1]
	p.screen.rev = s.seq + 1
	p.screen.parser.feed(p.screen, []byte("init"))
	s.notify()
	s.mu.Unlock()
	f0, err := s.NextFrame(ctx, 0)
	if err != nil {
		t.Fatal(err)
	}

	// Start synchronized update (?2026h): partial write should NOT emit until ?2026l
	s.mu.Lock()
	p.screen.rev = s.seq + 1
	p.screen.parser.feed(p.screen, []byte("\r\x1b[?2026hhalf-"))
	s.notify()
	s.mu.Unlock()

	done := make(chan Frame, 1)
	go func() {
		f, _ := s.NextFrame(ctx, f0.Sequence)
		done <- f
	}()

	time.Sleep(8 * time.Millisecond)
	select {
	case premature := <-done:
		t.Fatalf("emitted torn frame while ?2026h active: %+v", premature)
	default:
	}

	s.mu.Lock()
	p.screen.rev = s.seq + 1
	p.screen.parser.feed(p.screen, []byte("complete\x1b[?2026l"))
	s.notify()
	s.mu.Unlock()

	select {
	case f1 := <-done:
		if len(f1.Panes) != 1 || len(f1.Panes[0].Rows) == 0 || f1.Panes[0].Rows[0].Runs[0].Text != "half-complete" {
			t.Fatalf("coalesced synchronized frame = %+v", f1)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for synchronized frame release")
	}
}

func TestCellLayoutAndSyncOutputMode(t *testing.T) {
	if got := unsafe.Sizeof(cell{}); got != 16 {
		t.Fatalf("cell size = %d, want 16 bytes", got)
	}
	s := newScreen(Size{Cols: 80, Rows: 24})
	if r := string(s.parser.feed(s, []byte("\x1b[?2026$p"))); r != "\x1b[?2026;2$y" {
		t.Fatalf("initial mode 2026 query = %q", r)
	}
	if r := string(s.parser.feed(s, []byte("\x1b[?2026h\x1b[?2026$p"))); r != "\x1b[?2026;1$y" || !s.syncOutput {
		t.Fatalf("enabled mode 2026 query = %q (syncOutput=%v)", r, s.syncOutput)
	}
	if r := string(s.parser.feed(s, []byte("\x1b[?2026l\x1b[?2026$p"))); r != "\x1b[?2026;2$y" || s.syncOutput {
		t.Fatalf("disabled mode 2026 query = %q (syncOutput=%v)", r, s.syncOutput)
	}
}

func TestOSCDefaultColors(t *testing.T) {
	const queries = "\x1b]10;?\x07\x1b]11;?\x1b\\"
	const oldFG = "\x1b]10;rgb:dede/dede/dede\x1b\\"
	const oldBG = "\x1b]11;rgb:1616/1616/1616\x1b\\"
	const themeFG = "\x1b]10;rgb:0101/8080/ffff\x1b\\"
	const blackBG = "\x1b]11;rgb:0000/0000/0000\x1b\\"
	theme := DefaultColors{Foreground: RGBColor(1, 128, 255), Background: RGBColor(0, 0, 0)}
	for _, tc := range []struct {
		name   string
		colors DefaultColors
		input  string
		want   string
	}{
		{"zero", DefaultColors{}, queries, oldFG + oldBG},
		{"foreground only", DefaultColors{Foreground: theme.Foreground}, queries, themeFG + oldBG},
		{"indexed foreground", DefaultColors{Foreground: IndexedColor(7), Background: theme.Background}, queries, oldFG + blackBG},
		{"reset", theme, "\x1b[31;47m\x1b[?1049h\x1bc" + queries, themeFG + blackBG},
		{"alternate", theme, "\x1b[?1049h" + queries, themeFG + blackBG},
		{"tmux", theme, "\x1bPtmux;" + strings.ReplaceAll(queries, "\x1b", "\x1b\x1b") + "\x1b\\", themeFG + blackBG},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := newScreen(Size{Cols: 20, Rows: 5})
			s.defaultColors = tc.colors
			var got []byte
			for i := 0; i < len(tc.input); i++ {
				got = append(got, s.parser.feed(s, []byte(tc.input[i:i+1]))...)
			}
			if string(got) != tc.want {
				t.Errorf("replies = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestFastPathPacketSplitEquivalence(t *testing.T) {
	stream := []byte(
		"0123456789abcdef_SWAR_ASCII_run!\r\n" +
			"\x1b[38;2;120;200;255m●\x1b[0m \x1b[1m编译完成\x1b[0m · 耗时 12ms ─ ⠋⠙⠹\r\n" +
			"combining: e\u0301 终\u0301 1\ufe0f\u20e3 ❤\ufe0f 👩🏽‍💻 🇨🇳 カ\u3099 end\r\n",
	)
	whole := newScreen(Size{Cols: 40, Rows: 8})
	whole.parser.feed(whole, stream)

	for _, step := range []int{1, 2, 3, 5, 7, 8, 9, 13, 17} {
		split := newScreen(Size{Cols: 40, Rows: 8})
		for off := 0; off < len(stream); off += step {
			split.parser.feed(split, stream[off:min(off+step, len(stream))])
		}
		for i := range whole.main.lines {
			if want, got := whole.main.lines[i].wire(i), split.main.lines[i].wire(i); !reflect.DeepEqual(want, got) {
				t.Fatalf("step %d row %d: got %+v, want %+v", step, i, got, want)
			}
		}
	}
}

func TestStreamBoundariesAndClusters(t *testing.T) {
	v := []byte("abc\x1b[38;2;10;20;30m中👩🏽‍💻🇨🇳\x1b[0m\r\nx\x1b[6n")
	whole, split := newScreen(Size{Cols: 20, Rows: 5}), newScreen(Size{Cols: 20, Rows: 5})
	r := whole.parser.feed(whole, v)
	var sr []byte
	for i := range v {
		sr = append(sr, split.parser.feed(split, v[i:i+1])...)
	}
	for i, l := range whole.main.lines {
		if want, got := l.wire(i), split.main.lines[i].wire(i); !reflect.DeepEqual(want, got) {
			t.Fatalf("split row %d: got %+v, want %+v", i, got, want)
		}
	}
	if !bytes.Equal(r, sr) || string(r) != "\x1b[2;2R" {
		t.Fatalf("query responses: whole %q, split %q", r, sr)
	}
	for i, want := range []Run{
		{Col: 0, Width: 3, Text: "abc"},
		{Col: 3, Width: 2, Text: "中", Style: Style{Foreground: RGBColor(10, 20, 30)}},
		{Col: 5, Width: 2, Text: "👩🏽‍💻", Style: Style{Foreground: RGBColor(10, 20, 30)}},
		{Col: 7, Width: 2, Text: "🇨🇳", Style: Style{Foreground: RGBColor(10, 20, 30)}},
	} {
		if got := whole.main.lines[0].wire(0).Runs[i]; got != want {
			t.Errorf("run %d = %+v, want %+v", i, got, want)
		}
	}
}

func TestAlternateScreenAndPaste(t *testing.T) {
	s := newScreen(Size{Cols: 20, Rows: 5})
	s.parser.feed(s, []byte("shell>\x1b[?1049h\x1b[?2004happ"))
	if got := string(s.input(Input{Kind: "paste", Text: "a\r\nb"})); got != "\x1b[200~a\rb\x1b[201~" {
		t.Fatalf("paste = %q", got)
	}
	s.parser.feed(s, []byte("\x1b[?1049l"))
	if s.altActive || s.main.col != 6 || s.main.lines[0].wire(0).Runs[0].Text != "shell>" {
		t.Fatal("main screen or cursor was lost")
	}
}

func TestInlineImages(t *testing.T) {
	src := image.NewNRGBA(image.Rect(0, 0, 1, 1))
	src.SetNRGBA(0, 0, color.NRGBA{R: 255, A: 255})
	png, err := pngData(src)
	if err != nil {
		t.Fatal(err)
	}
	payload := base64.StdEncoding.EncodeToString(png)
	for name, seq := range map[string]string{
		"kitty": "\x1b_Ga=T,f=100,i=1,C=1,m=1;" + payload[:24] + "\x1b\\\x1b_Gm=0;" + payload[24:] + "\x1b\\",
		"tmux":  "\x1bPtmux;\x1b\x1b_Ga=T,f=100,i=1,C=1;" + payload + "\x1b\x1b\\\x1b\\",
		"sixel": "\x1bP0;1;0q\"1;1;6;6#1;2;100;0;0!6~\x1b\\",
		"iterm": "\x1b]1337;MultipartFile=inline=1;width=2\x07\x1b]1337;FilePart=" + payload + "\x07\x1b]1337;FileEnd\x07",
	} {
		t.Run(name, func(t *testing.T) {
			s := newScreen(Size{Cols: 20, Rows: 5})
			s.rev = 1
			for i := range len(seq) {
				s.parser.feed(s, []byte(seq[i:i+1]))
			}
			var f PaneFrame
			s.graphics.frame(&f, 0)
			if len(f.Images) != 1 || len(f.Placements) != 1 || f.Placements[0].RowID != s.active().lines[0].id {
				t.Fatalf("invalid image frame: assets=%d placements=%v", len(f.Images), f.Placements)
			}
			if len(f.Images[0].Pix) < 4 || f.Images[0].Pix[0] != 255 || f.Images[0].Pix[3] != 255 {
				t.Fatalf("missing direct NRGBA pixels: %v", f.Images[0].Pix)
			}
			pngBytes, err := f.Images[0].PNGData()
			if err != nil {
				t.Fatal(err)
			}
			decoded, _, err := image.Decode(bytes.NewReader(pngBytes))
			if err != nil {
				t.Fatal(err)
			}
			r, g, b, a := decoded.At(0, 0).RGBA()
			if r != 65535 || g != 0 || b != 0 || a != 65535 {
				t.Fatalf("pixel = %d %d %d %d", r, g, b, a)
			}
			s.rev++
			s.parser.feed(s, []byte("\x1b[2J"))
			var change PaneFrame
			s.graphics.frame(&change, 1)
			if !change.GraphicsChanged || len(change.Placements) != 0 || len(change.Images) != 0 {
				t.Fatal("clearing images did not update just the placements")
			}
		})
	}
}

func BenchmarkColoredOutput(b *testing.B) {
	var data strings.Builder
	for i := range 1000 {
		fmt.Fprintf(&data, "\x1b[32m%6d\x1b[0m  the quick brown fox jumps over the lazy dog \x1b[1;34m%x\x1b[0m\r\n", i, i*7919)
	}
	raw := []byte(data.String())
	screen := newScreen(Size{Cols: 80, Rows: 24})
	b.SetBytes(int64(len(raw)))
	for b.Loop() {
		screen.rev++
		screen.parser.feed(screen, raw)
	}
}

func BenchmarkTerminalWorkloads(b *testing.B) {
	for _, tc := range []struct{ name, line string }{
		{"Plain", "a build step produced a line of plain terminal output\r\n"},
		{"Unicode", "构建完成，正在运行测试 👩🏽‍💻 🇨🇳 e\u0301\r\n"},
		{"Redraw", "\x1b[4;12H\x1b[38;2;24;100;216;48;5;16m progress 99%\x1b[K\x1b[0m\x1b[6;1Hready"},
	} {
		b.Run(tc.name, func(b *testing.B) {
			data := []byte(strings.Repeat(tc.line, 1000))
			s := newScreen(Size{Cols: 80, Rows: 24})
			b.SetBytes(int64(len(data)))
			b.ReportAllocs()
			for b.Loop() {
				s.rev++
				s.parser.feed(s, data)
			}
		})
	}
}
