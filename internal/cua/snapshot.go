package cua

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"math"
	"strconv"
	"strings"
	"sync"
)

const (
	maxTrackedWindows   = 256
	maxTrackedSnapshots = 1024
)

// ElementFrame represents a UI element's bounding box in window/screen coordinates.
type ElementFrame struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
	W float64 `json:"w"`
	H float64 `json:"h"`
}

// ObservationScope preserves explicit query/max_elements/max_depth filters
// across subsequent observe:{} rereads of the same window.
type ObservationScope struct {
	Query       string
	HasQuery    bool
	MaxElements int
	MaxDepth    int
}

type windowEntry struct {
	snapshotID string
	scope      *ObservationScope
}

type elementMeta struct {
	Index int
	Token string
	Role  string
	Frame *ElementFrame
}

type snapshotMeta struct {
	windowKey        string
	sessionKey       string
	pid              int
	windowID         int
	driverSnapshotID string
	byToken          map[string]elementMeta
	byIndex          map[int]elementMeta
}

// SnapshotValidation describes the result of validating a caller-supplied snapshot_id.
type SnapshotValidation struct {
	OK               bool
	Reason           string // "unknown_snapshot" | "window_mismatch" | "superseded"
	LatestSnapshotID string
}

// ElementReference identifies a previously observed element by token.
type ElementReference struct {
	SnapshotID  string
	Index       int
	WindowID    int
	Role        string
	DriverToken string
}

// WindowSnapshotTracker tracks per-(session, pid, window_id) observation snapshots,
// driver snapshot ID aliases, element tokens/roles/frames, and staleness.
type WindowSnapshotTracker struct {
	mu             sync.Mutex
	latestByWindow map[string]*windowEntry
	windowOrder    []string
	metaByID       map[string]*snapshotMeta
	metaOrder      []string
	aliasToID      map[string]string
	seq            uint64
}

// NewWindowSnapshotTracker allocates an empty tracker.
func NewWindowSnapshotTracker() *WindowSnapshotTracker {
	return &WindowSnapshotTracker{
		latestByWindow: make(map[string]*windowEntry),
		metaByID:       make(map[string]*snapshotMeta),
		aliasToID:      make(map[string]string),
	}
}

func snapshotWindowKey(sessionKey string, pid, windowID int) string {
	return sessionKey + "\x00" + strconv.Itoa(pid) + "\x00" + strconv.Itoa(windowID)
}

func snapshotAliasKey(sessionKey, alias string) string {
	return sessionKey + "\x00" + alias
}

// Record creates a new host snapshot ID for (sessionKey, pid, windowID) and marks it latest.
func (t *WindowSnapshotTracker) Record(sessionKey string, pid, windowID int, scope *ObservationScope) string {
	t.mu.Lock()
	defer t.mu.Unlock()

	wk := snapshotWindowKey(sessionKey, pid, windowID)
	if _, exists := t.latestByWindow[wk]; !exists {
		for len(t.latestByWindow) >= maxTrackedWindows && len(t.windowOrder) > 0 {
			oldest := t.windowOrder[0]
			t.windowOrder = t.windowOrder[1:]
			delete(t.latestByWindow, oldest)
		}
		t.windowOrder = append(t.windowOrder, wk)
	}
	for len(t.metaByID) >= maxTrackedSnapshots && len(t.metaOrder) > 0 {
		oldest := t.metaOrder[0]
		t.metaOrder = t.metaOrder[1:]
		delete(t.metaByID, oldest)
		for ak, target := range t.aliasToID {
			if target == oldest {
				delete(t.aliasToID, ak)
			}
		}
	}

	t.seq++
	id := fmt.Sprintf("ws-%s-%s", strconv.FormatUint(t.seq, 36), randomShortHex(3))
	var scopeCopy *ObservationScope
	if scope != nil {
		cp := *scope
		scopeCopy = &cp
	} else if prev := t.latestByWindow[wk]; prev != nil && prev.scope != nil {
		cp := *prev.scope
		scopeCopy = &cp
	}

	t.latestByWindow[wk] = &windowEntry{
		snapshotID: id,
		scope:      scopeCopy,
	}
	t.metaByID[id] = &snapshotMeta{
		windowKey:  wk,
		sessionKey: sessionKey,
		pid:        pid,
		windowID:   windowID,
		byToken:    make(map[string]elementMeta),
		byIndex:    make(map[int]elementMeta),
	}
	t.metaOrder = append(t.metaOrder, id)
	return id
}

// ObservationScope returns the last recorded scope for a window, if any.
func (t *WindowSnapshotTracker) ObservationScope(sessionKey string, pid, windowID int) *ObservationScope {
	t.mu.Lock()
	defer t.mu.Unlock()
	if ent := t.latestByWindow[snapshotWindowKey(sessionKey, pid, windowID)]; ent != nil && ent.scope != nil {
		cp := *ent.scope
		return &cp
	}
	return nil
}

// Invalidate marks a window's latest snapshot stale without forgetting its scope.
func (t *WindowSnapshotTracker) Invalidate(sessionKey string, pid, windowID int) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if ent := t.latestByWindow[snapshotWindowKey(sessionKey, pid, windowID)]; ent != nil {
		ent.snapshotID = ""
	}
}

// ClearSession removes all tracked snapshots belonging to a closed session.
func (t *WindowSnapshotTracker) ClearSession(sessionKey string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	for wk, ent := range t.latestByWindow {
		if strings.HasPrefix(wk, sessionKey+"\x00") {
			ent.snapshotID = ""
			delete(t.latestByWindow, wk)
		}
	}
	for id, m := range t.metaByID {
		if m.sessionKey == sessionKey {
			delete(t.metaByID, id)
		}
	}
	for ak := range t.aliasToID {
		if strings.HasPrefix(ak, sessionKey+"\x00") {
			delete(t.aliasToID, ak)
		}
	}
}

// RegisterAlias links a driver-returned snapshot_id to our host snapshot ID.
func (t *WindowSnapshotTracker) RegisterAlias(hostSnapshotID, driverSnapshotID string) {
	if driverSnapshotID == "" || driverSnapshotID == hostSnapshotID {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	meta := t.metaByID[hostSnapshotID]
	if meta == nil {
		return
	}
	meta.driverSnapshotID = driverSnapshotID
	ak := snapshotAliasKey(meta.sessionKey, driverSnapshotID)
	t.aliasToID[ak] = hostSnapshotID
}

// DriverSnapshotID returns the underlying driver snapshot_id for a host or driver snapshot ID.
func (t *WindowSnapshotTracker) DriverSnapshotID(sessionKey, snapshotID string) string {
	t.mu.Lock()
	defer t.mu.Unlock()
	canon := t.resolveLocked(sessionKey, snapshotID)
	if meta := t.metaByID[canon]; meta != nil && meta.sessionKey == sessionKey {
		return meta.driverSnapshotID
	}
	return ""
}

// WindowID returns the window_id associated with a tracked snapshot ID.
func (t *WindowSnapshotTracker) WindowID(sessionKey, snapshotID string) (int, bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	canon := t.resolveLocked(sessionKey, snapshotID)
	if meta := t.metaByID[canon]; meta != nil && meta.sessionKey == sessionKey {
		return meta.windowID, true
	}
	return 0, false
}

// RecordElements indexes element tokens, indices, roles, and frames from a get_window_state response.
func (t *WindowSnapshotTracker) RecordElements(hostSnapshotID string, rawElements []any) {
	t.mu.Lock()
	defer t.mu.Unlock()
	meta := t.metaByID[hostSnapshotID]
	if meta == nil || len(rawElements) == 0 {
		return
	}
	limit := len(rawElements)
	if limit > 2000 {
		limit = 2000
	}
	for _, raw := range rawElements[:limit] {
		obj, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		idx, ok := readIntField(obj, "element_index")
		if !ok {
			continue
		}
		token, _ := obj["element_token"].(string)
		role, _ := obj["role"].(string)
		if role == "" {
			role, _ = obj["ax_role"].(string)
		}
		em := elementMeta{
			Index: idx,
			Token: token,
			Role:  role,
			Frame: readElementFrame(obj["frame"]),
		}
		meta.byIndex[idx] = em
		if token != "" {
			meta.byToken[token] = em
		}
	}
}

// SameSnapshot reports whether two snapshot IDs (host or driver aliases) refer to the same snapshot.
func (t *WindowSnapshotTracker) SameSnapshot(sessionKey, snapA, snapB string) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	ca := t.resolveLocked(sessionKey, snapA)
	cb := t.resolveLocked(sessionKey, snapB)
	if ca == "" || ca != cb {
		return false
	}
	meta := t.metaByID[ca]
	return meta != nil && meta.sessionKey == sessionKey
}

// ElementReference resolves an element_token (either driver `<driver_snap>:<idx>` or
// host `<ws-...>:<idx>`) back to its canonical host snapshot, index, window, role, and
// driver-native element token.
func (t *WindowSnapshotTracker) ElementReference(sessionKey, elementToken, optionalSnapshotID string) (ElementReference, bool) {
	t.mu.Lock()
	defer t.mu.Unlock()

	lookupInMeta := func(id string, meta *snapshotMeta) (ElementReference, bool) {
		if meta == nil || meta.sessionKey != sessionKey {
			return ElementReference{}, false
		}
		if em, ok := meta.byToken[elementToken]; ok {
			drvTok := em.Token
			if drvTok == "" && meta.driverSnapshotID != "" {
				drvTok = fmt.Sprintf("%s:%d", meta.driverSnapshotID, em.Index)
			}
			return ElementReference{
				SnapshotID:  id,
				Index:       em.Index,
				WindowID:    meta.windowID,
				Role:        em.Role,
				DriverToken: drvTok,
			}, true
		}
		// Support `<host_or_driver_snapshot_id>:<element_index>` tokens constructed from tree_markdown.
		if prefix, idx, ok := splitElementToken(elementToken); ok {
			if t.resolveLocked(sessionKey, prefix) == id {
				if em, hasIdx := meta.byIndex[idx]; hasIdx {
					drvTok := em.Token
					if drvTok == "" && meta.driverSnapshotID != "" {
						drvTok = fmt.Sprintf("%s:%d", meta.driverSnapshotID, idx)
					}
					return ElementReference{
						SnapshotID:  id,
						Index:       idx,
						WindowID:    meta.windowID,
						Role:        em.Role,
						DriverToken: drvTok,
					}, true
				}
				if meta.driverSnapshotID != "" {
					return ElementReference{
						SnapshotID:  id,
						Index:       idx,
						WindowID:    meta.windowID,
						DriverToken: fmt.Sprintf("%s:%d", meta.driverSnapshotID, idx),
					}, true
				}
			}
		}
		return ElementReference{}, false
	}

	if optionalSnapshotID != "" {
		canon := t.resolveLocked(sessionKey, optionalSnapshotID)
		return lookupInMeta(canon, t.metaByID[canon])
	}
	// Fast path when elementToken carries an explicit snapshot prefix.
	if prefix, _, ok := splitElementToken(elementToken); ok {
		canon := t.resolveLocked(sessionKey, prefix)
		if ref, found := lookupInMeta(canon, t.metaByID[canon]); found {
			return ref, true
		}
	}
	// Search newest snapshots first.
	for i := len(t.metaOrder) - 1; i >= 0; i-- {
		id := t.metaOrder[i]
		if ref, found := lookupInMeta(id, t.metaByID[id]); found {
			return ref, true
		}
	}
	return ElementReference{}, false
}

func splitElementToken(token string) (snapshotPrefix string, index int, ok bool) {
	colon := strings.LastIndexByte(token, ':')
	if colon <= 0 || colon >= len(token)-1 {
		return "", 0, false
	}
	idx, err := strconv.Atoi(token[colon+1:])
	if err != nil || idx < 0 {
		return "", 0, false
	}
	return token[:colon], idx, true
}

// ElementRole returns the recorded AX/UIA role for an element by token or (snapshot/window, index).
func (t *WindowSnapshotTracker) ElementRole(sessionKey string, pid int, windowID *int, snapshotID, elementToken string, elementIndex *int) string {
	t.mu.Lock()
	defer t.mu.Unlock()
	if elementToken != "" {
		if prefix, idx, ok := splitElementToken(elementToken); ok {
			canon := t.resolveLocked(sessionKey, prefix)
			if meta := t.metaByID[canon]; meta != nil && meta.sessionKey == sessionKey {
				if em, has := meta.byToken[elementToken]; has {
					return em.Role
				}
				if em, has := meta.byIndex[idx]; has {
					return em.Role
				}
			}
		}
		for i := len(t.metaOrder) - 1; i >= 0; i-- {
			meta := t.metaByID[t.metaOrder[i]]
			if meta == nil || meta.sessionKey != sessionKey {
				continue
			}
			if em, ok := meta.byToken[elementToken]; ok {
				return em.Role
			}
		}
	}
	if elementIndex == nil {
		return ""
	}
	var snapID string
	if snapshotID != "" {
		snapID = t.resolveLocked(sessionKey, snapshotID)
	} else if windowID != nil {
		if ent := t.latestByWindow[snapshotWindowKey(sessionKey, pid, *windowID)]; ent != nil {
			snapID = ent.snapshotID
		}
	}
	if meta := t.metaByID[snapID]; meta != nil && meta.sessionKey == sessionKey && meta.pid == pid {
		if em, ok := meta.byIndex[*elementIndex]; ok {
			return em.Role
		}
	}
	return ""
}

// Validate checks whether snapshotID is known, matches (pid, windowID), and has not been superseded.
func (t *WindowSnapshotTracker) Validate(sessionKey, snapshotID string, pid int, windowID *int) SnapshotValidation {
	t.mu.Lock()
	defer t.mu.Unlock()
	canon := t.resolveLocked(sessionKey, snapshotID)
	meta := t.metaByID[canon]
	if meta == nil || meta.sessionKey != sessionKey {
		return SnapshotValidation{OK: false, Reason: "unknown_snapshot"}
	}
	var latest string
	if ent := t.latestByWindow[meta.windowKey]; ent != nil {
		latest = ent.snapshotID
	}
	if meta.pid != pid || (windowID != nil && meta.windowID != *windowID) {
		return SnapshotValidation{OK: false, Reason: "window_mismatch", LatestSnapshotID: latest}
	}
	if latest != canon {
		return SnapshotValidation{OK: false, Reason: "superseded", LatestSnapshotID: latest}
	}
	return SnapshotValidation{OK: true}
}

func (t *WindowSnapshotTracker) resolveLocked(sessionKey, snapshotID string) string {
	if target, ok := t.aliasToID[snapshotAliasKey(sessionKey, snapshotID)]; ok {
		return target
	}
	return snapshotID
}

func readElementFrame(v any) *ElementFrame {
	obj, ok := v.(map[string]any)
	if !ok {
		return nil
	}
	x, okX := readFloatField(obj, "x")
	y, okY := readFloatField(obj, "y")
	w, okW := readFloatField(obj, "w")
	h, okH := readFloatField(obj, "h")
	if !okX || !okY || !okW || !okH {
		return nil
	}
	return &ElementFrame{X: x, Y: y, W: w, H: h}
}

func readFloatField(m map[string]any, key string) (float64, bool) {
	v, ok := m[key]
	if !ok || v == nil {
		return 0, false
	}
	switch n := v.(type) {
	case float64:
		if math.IsNaN(n) || math.IsInf(n, 0) {
			return 0, false
		}
		return n, true
	case int:
		return float64(n), true
	case int64:
		return float64(n), true
	}
	return 0, false
}

func readIntField(m map[string]any, key string) (int, bool) {
	v, ok := m[key]
	if !ok || v == nil {
		return 0, false
	}
	switch n := v.(type) {
	case int:
		return n, true
	case int64:
		return int(n), true
	case float64:
		if math.IsNaN(n) || math.IsInf(n, 0) || math.Trunc(n) != n {
			return 0, false
		}
		return int(n), true
	}
	return 0, false
}

func randomShortHex(nBytes int) string {
	buf := make([]byte, nBytes)
	if _, err := rand.Read(buf); err != nil {
		return "000000"[:min(6, nBytes*2)]
	}
	return hex.EncodeToString(buf)
}
