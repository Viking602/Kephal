package terminal

// contentEnd keeps explicit spaces and cells with a background. A wide glyph
// that wrapped early leaves padding outside the logical line.
func (l *line) contentEnd() int {
	if l.wrapAt != 0 {
		return l.wrapAt
	}
	for i := min(l.used, len(l.cells)); i > 0; i-- {
		if l.cells[i-1] != (cell{}) {
			return i
		}
	}
	return 0
}

func (s *screen) mainContentRows() int {
	b := s.main
	last := b.row
	if b.saved.valid {
		last = max(last, b.saved.row)
	}
	for i := len(b.lines) - 1; i > last; i-- {
		l := b.lines[i]
		if l.contentEnd() != 0 || b.lines[i-1].wrapAt != 0 {
			return i + 1
		}
		for _, p := range s.graphics.places {
			if p.RowID == l.id {
				return i + 1
			}
		}
	}
	return last + 1
}

func (s *screen) resizeMainHeight() {
	b := s.main
	rows := make([]*line, s.size.Rows)
	shift := 0
	if len(rows) < len(b.lines) {
		// Discard unused space below the prompt before moving text into history.
		drop := max(0, s.mainContentRows()-len(rows))
		for _, l := range b.lines[:drop] {
			s.pushHistory(l)
		}
		copy(rows, b.lines[drop:])
		for _, l := range b.lines[drop+len(rows):] {
			s.recycleRow(l)
		}
		shift = -drop
	} else {
		shift = min(len(rows)-len(b.lines), s.history.count)
		for i := shift - 1; i >= 0; i-- {
			rows[i] = s.history.popBack()
		}
		copy(rows[shift:], b.lines)
		for i := shift + len(b.lines); i < len(rows); i++ {
			rows[i] = s.emptyLine()
		}
	}
	b.lines = rows
	b.row = max(0, b.row+shift)
	if s.hasLast && !s.altActive {
		if nextRow := s.lastRow + shift; nextRow >= 0 && nextRow < len(rows) {
			s.lastRow = nextRow
		} else {
			s.clearLast()
		}
	}
	if b.saved.valid {
		b.saved.row = max(0, b.saved.row+shift)
	}
	for _, l := range rows {
		l.rev = s.rev
	}
}

type flowPoint struct {
	id       int64
	row, col int
	pending  bool
}

type flowMark struct {
	col   int
	after bool // delayed wrap: the cursor is after the last character
	cell  bool // a placement must have a cell even beyond the end of the text
	point flowPoint
}

// The viewport is a rolling window during reflow. Completed rows enter the
// byte-bounded history immediately, including when going from 500 columns to 1.
type reflowWriter struct {
	s         *screen
	window    []*line
	rows, col int
	line      *line
	positions []flowPoint
}

func (w *reflowWriter) next(id int64) {
	i := w.rows % len(w.window)
	if l := w.window[i]; l != nil {
		w.s.pushHistory(l)
	}
	l := w.s.emptyLine()
	if id != 0 {
		l.id = id
	}
	w.window[i], w.line = l, l
	w.rows++
	w.col = 0
}

func (w *reflowWriter) write(l *line, marks []*flowMark) {
	end := l.contentEnd()
	for _, m := range marks {
		n := m.col
		if m.cell || m.after {
			n++
		}
		end = max(end, min(len(l.cells), n))
	}
	width := w.s.size.Cols
	for col := 0; col < end; {
		c := l.cells[col]
		sourceWidth := 1
		if c.span == 2 {
			sourceWidth = 2
		}
		n := sourceWidth
		if len(l.cells) == 1 && c.ch >= 0x80 {
			n = l.cellNaturalWidth(c)
		}
		n = min(n, width)
		if w.col+n > width {
			w.line.wrapAt = w.col
			w.next(0)
		}
		if len(marks) != 0 {
			point := flowPoint{id: w.line.id, row: w.rows - 1, col: w.col}
			w.positions[col] = point
			if sourceWidth == 2 {
				point.col += n - 1
				w.positions[col+1] = point
			}
		}
		if c.ch&clusterBit != 0 {
			c.ch = w.line.addCluster(l.cellText(c))
		}
		c.span = 0
		if n == 2 {
			c.span = 2
			w.line.cells[w.col+1] = cell{span: trailing, fg: c.fg, bg: c.bg, attr: c.attr}
			w.line.hasWide = true
		}
		w.line.cells[w.col] = c
		w.col += n
		if c != (cell{}) && w.col > w.line.used {
			w.line.used = w.col
		}
		col += sourceWidth
	}
	for _, m := range marks {
		if !m.after && m.col < end {
			m.point = w.positions[m.col]
		} else {
			m.point = flowPoint{id: w.line.id, row: w.rows - 1, col: min(w.col, width-1), pending: w.col == width}
		}
	}
}

func (s *screen) reflowMain() {
	b := s.main
	used := s.mainContentRows()
	oldHistory := s.history
	s.history = scrollback{start: oldHistory.start}
	w := reflowWriter{s: s, window: make([]*line, s.size.Rows), positions: make([]flowPoint, len(b.lines[0].cells))}
	marks := make(map[int64][]*flowMark)
	add := func(id int64, m *flowMark) { marks[id] = append(marks[id], m) }
	cursor := flowMark{col: b.col, after: b.pending}
	saved := flowMark{col: b.saved.col, after: b.saved.pending}
	var top flowMark
	add(b.lines[0].id, &top)
	add(b.lines[b.row].id, &cursor)
	if b.saved.valid {
		add(b.lines[b.saved.row].id, &saved)
	}
	last := flowMark{col: s.lastCol, cell: true}
	if s.hasLast && !s.altActive {
		add(b.lines[s.lastRow].id, &last)
	}
	// Rebuilding history can expire rows. Resolve image anchors before
	// discarding any placements, including ones on the inactive screen.
	places := s.graphics.places
	s.graphics.places = nil
	images := make([]flowMark, len(places))
	for i, p := range places {
		images[i] = flowMark{col: p.Col, cell: true}
		add(p.RowID, &images[i])
	}
	continued := false
	write := func(l *line) {
		if !continued {
			w.next(l.id)
		}
		w.write(l, marks[l.id])
		continued = l.wrapAt != 0
	}
	for i := range oldHistory.count {
		l := oldHistory.at(i).line
		write(l)
		s.recycleRow(l)
	}
	for _, l := range b.lines[:used] {
		write(l)
		s.recycleRow(l)
	}
	// Preserve blank space below the cursor when it fits. Narrowing may
	// consume that space; widening can bring history back onto the screen.
	padding := min(len(b.lines)-used, max(0, s.size.Rows-(w.rows-top.point.row)))
	for i := range max(padding, s.size.Rows-w.rows) {
		var id int64
		if used+i < len(b.lines) {
			id = b.lines[used+i].id
		}
		w.next(id)
	}
	for _, l := range b.lines[used:] {
		s.recycleRow(l)
	}
	first := w.rows - s.size.Rows
	b.lines = make([]*line, s.size.Rows)
	for i := range b.lines {
		b.lines[i] = w.window[(first+i)%len(w.window)]
	}
	restore := func(p flowPoint) (int, int, bool) {
		return min(max(p.row-first, 0), s.size.Rows-1), p.col, p.pending && s.wrap
	}
	b.row, b.col, b.pending = restore(cursor.point)
	if b.saved.valid {
		b.saved.row, b.saved.col, b.saved.pending = restore(saved.point)
	}
	if !s.altActive {
		s.clearLast()
		if last.point.id != 0 && last.point.row >= first {
			s.hasLast, s.lastRow, s.lastCol = true, last.point.row-first, last.point.col
			s.canJoinNext = isJoinerOrPrepend(s.lastRune)
		}
	}
	s.graphics.places = places[:0]
	for i, p := range places {
		if to := images[i].point; to.id != 0 {
			if to.row < first-s.history.count {
				continue
			}
			p.RowID, p.Col = to.id, to.col
		}
		s.graphics.places = append(s.graphics.places, p)
	}
}

// Full-screen applications own their coordinates and repaint after PTY resize.
// Resize the alternate grid in place and keep its contents out of scrollback.
func (s *screen) resizeAlternate() {
	b := s.alt
	oldCols := len(b.lines[0].cells)
	if len(b.lines) > s.size.Rows {
		for _, l := range b.lines[s.size.Rows:] {
			s.recycleRow(l)
		}
		b.lines = b.lines[:s.size.Rows]
	}
	for len(b.lines) < s.size.Rows {
		b.lines = append(b.lines, s.emptyLine())
	}
	for _, l := range b.lines {
		if len(l.cells) != s.size.Cols {
			cells := make([]cell, s.size.Cols)
			copied := copy(cells, l.cells[:min(l.used, len(l.cells))])
			if len(cells) > 0 && cells[len(cells)-1].span == 2 {
				cells[len(cells)-1] = cell{}
			}
			l.cells, l.wrapAt, l.used = cells, 0, min(l.used, copied)
			l.touch(s.rev)
		}
		l.rev = s.rev
	}
	clamp := func(row, col int, pending bool) (int, int, bool) {
		if pending && oldCols != s.size.Cols {
			col++
			pending = false
		}
		return min(row, s.size.Rows-1), min(col, s.size.Cols-1), pending
	}
	b.row, b.col, b.pending = clamp(b.row, b.col, b.pending)
	if b.saved.valid {
		b.saved.row, b.saved.col, b.saved.pending = clamp(b.saved.row, b.saved.col, b.saved.pending)
	}
}
