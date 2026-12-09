package terminal

import (
	"reflect"
	"strings"
	"testing"
)

func retainedRows(s *screen) []*line {
	rows := make([]*line, 0, s.history.count+len(s.main.lines))
	for i := range s.history.count {
		rows = append(rows, s.history.at(i).line)
	}
	return append(rows, s.main.lines...)
}

// Reconstruct the contents from cells, independently of the frame encoder.
func retainedText(t *testing.T, s *screen) string {
	t.Helper()
	var out strings.Builder
	ids := make(map[int64]bool)
	for _, l := range retainedRows(s) {
		if ids[l.id] || len(l.cells) != s.size.Cols {
			t.Fatalf("invalid row %d with %d cells at %+v", l.id, len(l.cells), s.size)
		}
		ids[l.id] = true
		for i, c := range l.cells {
			if (c.span == trailing) != (i > 0 && l.cells[i-1].span == 2) || c.span == 2 && i+1 == len(l.cells) {
				t.Fatalf("broken wide glyph in row %d col %d at %+v", l.id, i, s.size)
			}
		}
		for _, c := range l.cells[:l.contentEnd()] {
			txt := l.cellText(c)
			switch {
			case c.span == trailing:
			case txt == "":
				out.WriteByte(' ')
			default:
				out.WriteString(txt)
			}
		}
		if l.wrapAt == 0 {
			out.WriteByte('\n')
		}
	}
	return strings.TrimRight(out.String(), "\n")
}

func TestReflowPreservesLogicalLinesAndCursor(t *testing.T) {
	s := newScreen(Size{Cols: 5, Rows: 4})
	s.rev++
	s.parser.feed(s, []byte("1234\x1b[31m界👩🏽‍💻\x1b[0m  end\r\n\r\nnext\r\n终é"))
	want := "1234界👩🏽‍💻  end\n\nnext\n终é"
	if r := retainedRows(s)[0].wire(0); !r.Wrapped || r.WrapWidth != 4 {
		t.Fatalf("wide glyph at margin gave row %+v", r)
	}
	for _, cols := range []int{3, 9, 1, 2, 6, 17, 5} {
		s.rev++
		s.resize(Size{Cols: cols, Rows: 4})
		if got := retainedText(t, s); got != want {
			t.Fatalf("%d columns: got %q, want %q", cols, got, want)
		}
		for _, l := range retainedRows(s) {
			for _, c := range l.cells {
				txt := l.cellText(c)
				if txt == "界" || txt == "👩🏽‍💻" {
					if c.fg != IndexedColor(1) || c.span == 2 != (cols >= 2) {
						t.Fatalf("%d columns: glyph %+v", cols, c)
					}
				}
			}
		}
	}
	s.parser.feed(s, []byte("\u0327!"))
	if got := retainedText(t, s); got != want+"\u0327!" || s.lastGlyph() != "!" {
		t.Fatalf("continued input at the restored cursor = %q", got)
	}
}

func TestReflowDelayedWrapAndAlternateScreen(t *testing.T) {
	s := newScreen(Size{Cols: 4, Rows: 4})
	s.parser.feed(s, []byte("abcd\x1b7XY"))
	s.resize(Size{Cols: 2, Rows: 5})
	s.parser.feed(s, []byte("\x1b8!"))
	if got := retainedText(t, s); got != "abcd!Y" {
		t.Fatalf("saved delayed wrap overwrote text: %q", got)
	}
	s.resize(Size{Cols: 4, Rows: 5})
	s.parser.feed(s, []byte("\x1b[?1049h\x1b[2;2H界"))
	s.resize(Size{Cols: 5, Rows: 4})
	if got := s.alt.lines[1].cells[1]; s.alt.lines[1].cellText(got) != "界" || got.span != 2 {
		t.Fatalf("alternate grid moved: %+v", got)
	}
	s.resize(Size{Cols: 2, Rows: 4})
	if got := s.alt.lines[1].cells[1]; got != (cell{}) {
		t.Fatalf("clipped alternate glyph = %+v", got)
	}
	s.parser.feed(s, []byte("\x1b[?1049l?"))
	if got := retainedText(t, s); got != "abcd!?" {
		t.Fatalf("alternate exit cursor or history: %q", got)
	}
}

func TestReflowAnchorsPicturesAndOnlyResendsPlacements(t *testing.T) {
	s := newScreen(Size{Cols: 6, Rows: 4})
	s.rev++
	s.parser.feed(s, []byte("alpha界B"))
	img, _ := s.graphics.store([]byte("image"), nil, 2, 2, 1, s.rev)
	s.place(Placement{ImageID: img.ID, Width: 2, Height: 2}, 0, false)
	s.parser.feed(s, []byte("X\r\nnext\r\nmore"))
	s.move(s.main.row, 5)
	s.place(Placement{ImageID: img.ID, Width: 2, Height: 2}, 0, false)
	s.move(s.main.row, 0)
	for _, width := range []int{3, 1, 9} {
		s.rev++
		s.resize(Size{Cols: width, Rows: 4})
		var f PaneFrame
		s.graphics.frame(&f, s.rev-1)
		if !f.GraphicsChanged || len(f.Images) != 0 || len(f.Placements) != 2 {
			t.Fatalf("width %d: placements %v, %d retransmitted images", width, f.Placements, len(f.Images))
		}
		for i, p := range f.Placements {
			found := false
			for _, l := range retainedRows(s) {
				if l.id == p.RowID {
					found = true
					want := []string{"X", ""}[i]
					if got := l.cellText(l.cells[p.Col]); got != want {
						t.Fatalf("width %d: image %d anchored to %q, want %q", width, i, got, want)
					}
				}
			}
			if !found {
				t.Fatalf("image %d lost its row", i)
			}
		}
	}
}

func TestResizeHeightRecoversHistoryAndKeepsIDs(t *testing.T) {
	s := newScreen(Size{Cols: 8, Rows: 3})
	s.parser.feed(s, []byte("one\r\ntwo\r\nthree\r\nfour"))
	rows := retainedRows(s)
	s.resize(Size{Cols: 8, Rows: 7})
	if s.history.count != 0 || s.history.bytes != 0 || s.main.row != 3 {
		t.Fatalf("expanded history %d bytes %d, cursor %d", s.history.count, s.history.bytes, s.main.row)
	}
	s.resize(Size{Cols: 8, Rows: 2})
	if !reflect.DeepEqual(rows, retainedRows(s)) || s.history.count != 2 || s.main.row != 1 {
		t.Fatal("height-only resize replaced or lost rows")
	}
	s.parser.feed(s, []byte(strings.Repeat("log\r\n", 12000)))
	for _, cols := range []int{1, 500, 7} {
		s.resize(Size{Cols: cols, Rows: 2})
		h := &s.history
		cost := 0
		for i := range h.count {
			cost += h.at(i).cost
		}
		if cost != h.bytes || cost > historyLimit || h.start == 0 {
			t.Fatalf("%d columns: history accounting %d, %d, start %d", cols, cost, h.bytes, h.start)
		}
		retainedText(t, s)
	}
}

func TestNumericCSIPacketBoundaries(t *testing.T) {
	raw := []byte("\x1b[1;38:2::12:34:56;48;5;253mA\x1b[22;39;49mB\x1b[38;2;70;80;90mC\x1b[mD\x1b[31\x18E\x1b[" + strings.Repeat("1", 514) + "mF")
	for _, chunk := range []int{1, 2, 3, 7, len(raw)} {
		s := newScreen(Size{Cols: 10, Rows: 1})
		for i := 0; i < len(raw); i += chunk {
			s.parser.feed(s, raw[i:min(i+chunk, len(raw))])
		}
		want := []Style{{Attr: Bold, Foreground: RGBColor(12, 34, 56), Background: IndexedColor(253)}, {}, {Foreground: RGBColor(70, 80, 90)}, {}, {}, {}}
		for i, style := range want {
			c := s.main.lines[0].cells[i]
			if c.style() != style || s.main.lines[0].cellText(c) != string(rune('A'+i)) {
				t.Fatalf("chunk %d col %d: %+v", chunk, i, c)
			}
		}
	}
}
