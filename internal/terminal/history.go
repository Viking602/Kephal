package terminal

type historyLine struct {
	line *line
	rev  int64
	cost int
}

// start numbers the oldest retained row on the wire. Slots wrap independently
// of that number, so evicting one row does not move or allocate other rows.
type scrollback struct {
	slots       []historyLine
	head, count int
	bytes       int
	start       int64
}

func (h *scrollback) slot(i int) int {
	return (h.head + i) & (len(h.slots) - 1)
}

func (h *scrollback) at(i int) historyLine { return h.slots[h.slot(i)] }

func (h *scrollback) push(entry historyLine) {
	if h.count == len(h.slots) {
		slots := make([]historyLine, max(256, 2*h.count))
		n := copy(slots, h.slots[h.head:])
		copy(slots[n:], h.slots[:h.head])
		h.head, h.slots = 0, slots
	}
	h.slots[h.slot(h.count)] = entry
	h.count++
	h.bytes += entry.cost
}

func (h *scrollback) popFront() *line {
	e := h.slots[h.head]
	h.slots[h.head] = historyLine{}
	h.head = h.slot(1)
	h.count--
	h.bytes -= e.cost
	h.start++
	return e.line
}

func (h *scrollback) popBack() *line {
	i := h.slot(h.count - 1)
	e := h.slots[i]
	h.slots[i] = historyLine{}
	h.count--
	h.bytes -= e.cost
	return e.line
}

func (s *screen) pushHistory(l *line) {
	cost := 64 + 16*len(l.cells) + l.clusterBytes
	h := &s.history
	for h.count > 0 && h.bytes+cost > historyLimit {
		s.recycleRow(h.popFront())
	}
	h.push(historyLine{l, s.rev, cost})
}

// pushHistorySwap pushes evicted into history and returns a fresh bottom row,
// reusing the evicted oldest history row directly in steady state without spareRows churn.
func (s *screen) pushHistorySwap(evicted *line) *line {
	cost := 64 + 16*len(evicted.cells) + evicted.clusterBytes
	h := &s.history
	if s.style.Background == 0 && len(s.graphics.places) == 0 && h.count > 0 && h.bytes+cost > historyLimit {
		front := h.slots[h.head]
		if h.bytes-front.cost+cost <= historyLimit && len(front.line.cells) == s.size.Cols && len(front.line.clusters) == 0 {
			reuse := front.line
			h.bytes += cost - front.cost
			h.start++
			if h.count == len(h.slots) {
				h.slots[h.head] = historyLine{evicted, s.rev, cost}
				h.head = h.slot(1)
			} else {
				h.slots[h.head] = historyLine{}
				h.head = h.slot(1)
				h.slots[h.slot(h.count-1)] = historyLine{evicted, s.rev, cost}
			}
			if reuse.used > 0 {
				clear(reuse.cells[:reuse.used])
			}
			if reuse.cache != nil {
				reuse.cache = nil
			}
			s.nextRowID++
			reuse.id, reuse.rev = s.nextRowID, s.rev
			reuse.wrapAt, reuse.used, reuse.clusterBytes, reuse.hasWide = 0, 0, 0, false
			return reuse
		}
	}
	s.pushHistory(evicted)
	return s.newLine()
}

func (s *screen) clearHistory() {
	for s.history.count > 0 {
		s.recycleRow(s.history.popFront())
	}
}
