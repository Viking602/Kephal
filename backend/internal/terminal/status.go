package terminal

import (
	"encoding/base64"
	"slices"
	"strings"
	"unicode/utf8"
)

// OSC 7501 (Program Status Protocol) constants and limits.
const (
	osc7501MaxSequenceBytes = 4096
	osc7501MaxTitleEncoded  = 256
	osc7501MaxTitleDecoded  = 192
	osc7501MaxMsgEncoded    = 2732
	osc7501MaxMsgDecoded    = 2048
	osc7501MaxAppBytes      = 32
	osc7501MaxIDBytes       = 128
	osc7501MaxIDSegmentLen  = 32
	osc7501MaxIDDepth       = 8
	maxProgramStatusRecords = 128

	osc7501QueryReply = "\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\"
)

// ProgramState is the execution state reported by a program via OSC 7501.
type ProgramState string

const (
	ProgramStateIdle    ProgramState = "idle"
	ProgramStateWorking ProgramState = "working"
	ProgramStateDone    ProgramState = "done"
	ProgramStateBlocked ProgramState = "blocked"
	ProgramStateError   ProgramState = "error"
	ProgramStateClear   ProgramState = "clear"
)

// ProgramBlockKind refines why a program is in the blocked state.
type ProgramBlockKind string

const (
	ProgramBlockPermission ProgramBlockKind = "permission"
	ProgramBlockQuestion   ProgramBlockKind = "question"
	ProgramBlockAuth       ProgramBlockKind = "auth"
)

// ProgramStatus holds one active OSC 7501 status record for a terminal pane.
// An empty ID identifies the pane's root record; a slash-separated ID identifies
// a hierarchical sub-task record (e.g. "build/tests").
type ProgramStatus struct {
	ID        string           `json:"id,omitempty"`
	State     ProgramState     `json:"state"`
	Kind      ProgramBlockKind `json:"kind,omitempty"`
	Progress  *int             `json:"progress,omitempty"`
	App       string           `json:"app,omitempty"`
	Title     string           `json:"title,omitempty"`
	Message   string           `json:"msg,omitempty"`
	UpdatedAt int64            `json:"updatedAt,omitempty"`
}

// Ephemeral reports whether s represents active execution state that should be
// pruned automatically when a command finishes (OSC 133;A / 133;D) or the PTY exits.
func (s ProgramStatus) Ephemeral() bool {
	return s.State == ProgramStateWorking || s.State == ProgramStateBlocked
}

func (s ProgramStatus) clone() ProgramStatus {
	out := s
	if s.Progress != nil {
		v := *s.Progress
		out.Progress = &v
	}
	return out
}

func (s ProgramStatus) equalContent(other ProgramStatus) bool {
	if s.ID != other.ID || s.State != other.State || s.Kind != other.Kind ||
		s.App != other.App || s.Title != other.Title || s.Message != other.Message {
		return false
	}
	if s.Progress == nil && other.Progress == nil {
		return true
	}
	if s.Progress == nil || other.Progress == nil {
		return false
	}
	return *s.Progress == *other.Progress
}

type programStatusStore struct {
	records map[string]ProgramStatus
	clock   int64
}

func (st *programStatusStore) apply(rec ProgramStatus) bool {
	if rec.State == ProgramStateClear {
		return st.clearID(rec.ID)
	}
	if st.records == nil {
		st.records = make(map[string]ProgramStatus)
	}
	st.clock++
	rec.UpdatedAt = st.clock
	if _, exists := st.records[rec.ID]; !exists && len(st.records) >= maxProgramStatusRecords {
		st.evictOldest()
	}
	st.records[rec.ID] = rec.clone()
	return true
}

func (st *programStatusStore) evictOldest() {
	var oldestKey string
	var oldestAt int64
	first := true
	for k, v := range st.records {
		if first || v.UpdatedAt < oldestAt || (v.UpdatedAt == oldestAt && k < oldestKey) {
			oldestKey = k
			oldestAt = v.UpdatedAt
			first = false
		}
	}
	if !first {
		delete(st.records, oldestKey)
	}
}

func (st *programStatusStore) clearID(id string) bool {
	if len(st.records) == 0 {
		return false
	}
	if id == "" {
		clear(st.records)
		return true
	}
	prefix := id + "/"
	removed := false
	for k := range st.records {
		if k == id || strings.HasPrefix(k, prefix) {
			delete(st.records, k)
			removed = true
		}
	}
	return removed
}

func (st *programStatusStore) clearAll() bool {
	if len(st.records) == 0 {
		return false
	}
	clear(st.records)
	return true
}

// pruneEphemeral drops active execution records (working, blocked) while
// preserving settled states (done, error, idle).
func (st *programStatusStore) pruneEphemeral() bool {
	if len(st.records) == 0 {
		return false
	}
	removed := false
	for k, v := range st.records {
		if v.Ephemeral() {
			delete(st.records, k)
			removed = true
		}
	}
	return removed
}

// snapshot returns an immutable copy of all active records sorted deterministically
// (root record first, then sub-tasks by hierarchical ID).
func (st *programStatusStore) snapshot() []ProgramStatus {
	if len(st.records) == 0 {
		return nil
	}
	out := make([]ProgramStatus, 0, len(st.records))
	for _, rec := range st.records {
		out = append(out, rec.clone())
	}
	slices.SortFunc(out, func(a, b ProgramStatus) int {
		return strings.Compare(a.ID, b.ID)
	})
	return out
}

func programStatePriority(st ProgramState) int {
	switch st {
	case ProgramStateBlocked:
		return 5
	case ProgramStateError:
		return 4
	case ProgramStateWorking:
		return 3
	case ProgramStateDone:
		return 2
	case ProgramStateIdle:
		return 1
	default:
		return 0
	}
}

// SelectPrimaryProgramStatus chooses the highest-priority status record for
// compact UI indicators (blocked > error > working > done > idle).
func SelectPrimaryProgramStatus(statuses []ProgramStatus) *ProgramStatus {
	if len(statuses) == 0 {
		return nil
	}
	best := statuses[0]
	bestPrio := programStatePriority(best.State)
	for _, cur := range statuses[1:] {
		prio := programStatePriority(cur.State)
		if prio > bestPrio {
			best, bestPrio = cur, prio
			continue
		}
		if prio < bestPrio {
			continue
		}
		// For active working records, prefer the root record when present;
		// otherwise prefer the most recently updated record.
		if cur.State == ProgramStateWorking && (cur.ID == "") != (best.ID == "") {
			if cur.ID == "" {
				best = cur
			}
			continue
		}
		if cur.UpdatedAt > best.UpdatedAt || (cur.UpdatedAt == best.UpdatedAt && cur.ID < best.ID) {
			best = cur
		}
	}
	cp := best.clone()
	return &cp
}

// ParseOSC7501 parses the value portion of an OSC 7501 sequence ("7501;<value>").
// rawLen is the total byte length of the full OSC sequence including ESC ] and terminator.
func ParseOSC7501(value string, rawLen int) (rec ProgramStatus, isQuery bool, ok bool) {
	return parseOSC7501(value, rawLen)
}

// parseOSC7501 parses the value portion of an OSC 7501 sequence ("7501;<value>").
// rawLen is the total byte length of the full OSC sequence including ESC ] and terminator.
func parseOSC7501(value string, rawLen int) (rec ProgramStatus, isQuery bool, ok bool) {
	if rawLen > osc7501MaxSequenceBytes {
		return ProgramStatus{}, false, false
	}
	if value == "?" {
		return ProgramStatus{}, true, true
	}
	if value == "" {
		return ProgramStatus{}, false, false
	}

	var (
		rawState    string
		hasState    bool
		rawID       string
		hasID       bool
		rawKind     string
		hasKind     bool
		rawProgress string
		hasProgress bool
		rawApp      string
		hasApp      bool
		rawTitle    string
		hasTitle    bool
		rawMsg      string
		hasMsg      bool
	)

	rest := value
	for {
		var seg string
		if idx := strings.IndexByte(rest, ':'); idx >= 0 {
			seg, rest = rest[:idx], rest[idx+1:]
		} else {
			seg, rest = rest, ""
		}
		key, val, hasEq := strings.Cut(seg, "=")
		if !hasEq || key == "" {
			return ProgramStatus{}, false, false
		}
		// Duplicate keys: last value wins. Unknown keys: silently ignored.
		switch key {
		case "state":
			rawState, hasState = val, true
		case "id":
			rawID, hasID = val, true
		case "kind":
			rawKind, hasKind = val, true
		case "progress":
			rawProgress, hasProgress = val, true
		case "app":
			rawApp, hasApp = val, true
		case "title":
			rawTitle, hasTitle = val, true
		case "msg":
			rawMsg, hasMsg = val, true
		}
		if rest == "" {
			// Guard against trailing colon producing an empty segment ("state=idle:").
			if strings.HasSuffix(value, ":") {
				return ProgramStatus{}, false, false
			}
			break
		}
	}

	if !hasState {
		return ProgramStatus{}, false, false
	}
	switch ProgramState(rawState) {
	case ProgramStateIdle, ProgramStateWorking, ProgramStateDone,
		ProgramStateBlocked, ProgramStateError, ProgramStateClear:
		rec.State = ProgramState(rawState)
	default:
		return ProgramStatus{}, false, false
	}

	if hasID {
		if !validOSC7501ID(rawID) {
			return ProgramStatus{}, false, false
		}
		rec.ID = rawID
	}

	if hasApp {
		if !validOSC7501Token(rawApp, osc7501MaxAppBytes) {
			return ProgramStatus{}, false, false
		}
		rec.App = rawApp
	}

	if hasProgress {
		pct, hasPct, valid := parseOSC7501Progress(rawProgress)
		if !valid {
			return ProgramStatus{}, false, false
		}
		if hasPct && (rec.State == ProgramStateWorking || rec.State == ProgramStateBlocked) {
			rec.Progress = &pct
		}
	}

	if hasKind && rec.State == ProgramStateBlocked {
		switch ProgramBlockKind(rawKind) {
		case ProgramBlockPermission, ProgramBlockQuestion, ProgramBlockAuth:
			rec.Kind = ProgramBlockKind(rawKind)
		}
	}

	if hasTitle {
		decoded, valid := decodeOSC7501Base64(rawTitle, osc7501MaxTitleEncoded, osc7501MaxTitleDecoded)
		if !valid {
			return ProgramStatus{}, false, false
		}
		rec.Title = decoded
	}

	if hasMsg {
		decoded, valid := decodeOSC7501Base64(rawMsg, osc7501MaxMsgEncoded, osc7501MaxMsgDecoded)
		if !valid {
			return ProgramStatus{}, false, false
		}
		rec.Message = decoded
	}

	return rec, false, true
}

func validOSC7501Token(s string, maxLen int) bool {
	if len(s) == 0 || len(s) > maxLen {
		return false
	}
	for i := 0; i < len(s); i++ {
		b := s[i]
		if !((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') ||
			b == '_' || b == '.' || b == '+' || b == '-') {
			return false
		}
	}
	return true
}

func validOSC7501ID(id string) bool {
	if len(id) == 0 || len(id) > osc7501MaxIDBytes {
		return false
	}
	segments := 0
	rest := id
	for {
		segments++
		if segments > osc7501MaxIDDepth {
			return false
		}
		idx := strings.IndexByte(rest, '/')
		if idx < 0 {
			return validOSC7501Token(rest, osc7501MaxIDSegmentLen)
		}
		if !validOSC7501Token(rest[:idx], osc7501MaxIDSegmentLen) {
			return false
		}
		rest = rest[idx+1:]
		if rest == "" {
			return false
		}
	}
}

func parseOSC7501Progress(s string) (val int, present bool, ok bool) {
	if s == "-1" {
		return 0, false, true
	}
	if len(s) == 0 || len(s) > 3 {
		return 0, false, false
	}
	n := 0
	for i := 0; i < len(s); i++ {
		b := s[i]
		if b < '0' || b > '9' {
			return 0, false, false
		}
		n = n*10 + int(b-'0')
	}
	if n > 100 {
		return 0, false, false
	}
	return n, true, true
}

func decodeOSC7501Base64(raw string, maxEncoded, maxDecoded int) (string, bool) {
	if len(raw) > maxEncoded {
		return "", false
	}
	if raw == "" {
		return "", true
	}
	pad := 0
	for i := 0; i < len(raw); i++ {
		b := raw[i]
		if b == '=' {
			pad++
			if pad > 2 {
				return "", false
			}
			continue
		}
		if pad > 0 {
			return "", false
		}
		if !((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '+' || b == '/') {
			return "", false
		}
	}
	var (
		decoded []byte
		err     error
	)
	if pad > 0 {
		if len(raw)%4 != 0 {
			return "", false
		}
		decoded, err = base64.StdEncoding.DecodeString(raw)
	} else {
		decoded, err = base64.RawStdEncoding.DecodeString(raw)
	}
	if err != nil || len(decoded) > maxDecoded || !utf8.Valid(decoded) {
		return "", false
	}
	for _, r := range string(decoded) {
		if r <= 0x1F || r == 0x7F || (r >= 0x80 && r <= 0x9F) {
			return "", false
		}
	}
	return string(decoded), true
}

func (s *screen) handleOSC7501(p *parser, value string, rawLen int) {
	rec, isQuery, ok := parseOSC7501(value, rawLen)
	if !ok {
		return
	}
	if isQuery {
		p.reply(osc7501QueryReply)
		return
	}
	if s.programStatus.apply(rec) {
		s.statusRev = s.rev
	}
}

// handleOSC133 handles FinalTerm / shell integration markers (OSC 133;A / 133;D)
// to automatically discard ephemeral OSC 7501 working/blocked states when a
// foreground command exits or returns to a shell prompt.
func (s *screen) handleOSC133(value string) {
	mark, _, _ := strings.Cut(value, ";")
	switch mark {
	case "A", "D":
		if s.programStatus.pruneEphemeral() {
			s.statusRev = s.rev
		}
		s.loc.probeRequested = true
	}
}
