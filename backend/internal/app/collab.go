package app

import (
	"context"
	"fmt"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

const (
	maxPeerMessagesPerThread = 200
	maxPeerWaitDuration      = 25 * time.Second
	maxPeerWakesPerRun       = 3
	maxPeerWakesPerTargetMin = 6
)

// FileClaim records an active advisory file or directory claim held by a running session
// inside a shared project workspace so sibling sessions avoid editing overlapping files.
type FileClaim struct {
	ThreadID  string    `json:"thread_id"`
	Title     string    `json:"title,omitempty"`
	Runtime   string    `json:"runtime,omitempty"`
	Path      string    `json:"path"`
	Note      string    `json:"note,omitempty"`
	ClaimedAt time.Time `json:"claimed_at"`
}

// FileConflict describes an overlapping path already claimed by another active sibling session.
type FileConflict struct {
	RequestedPath string    `json:"requested_path"`
	ClaimedPath   string    `json:"claimed_path"`
	OwnerThreadID string    `json:"owner_thread_id"`
	OwnerTitle    string    `json:"owner_title,omitempty"`
	OwnerRuntime  string    `json:"owner_runtime,omitempty"`
	Note          string    `json:"note,omitempty"`
	ClaimedAt     time.Time `json:"claimed_at"`
}

// ClaimFilesResult is returned by tool.session_claim_files.
type ClaimFilesResult struct {
	OK        bool           `json:"ok"`
	Claimed   []string       `json:"claimed,omitempty"`
	Conflicts []FileConflict `json:"conflicts,omitempty"`
	Hint      string         `json:"hint,omitempty"`
}

// ReleaseFilesResult is returned by tool.session_release_files.
type ReleaseFilesResult struct {
	Released  []string `json:"released,omitempty"`
	Remaining []string `json:"remaining,omitempty"`
}

// PeerMessage represents a direct bilateral message between two sibling sessions in the same project.
type PeerMessage struct {
	ID           string    `json:"id"`
	ProjectID    string    `json:"project_id,omitempty"`
	FromThreadID string    `json:"from_thread_id"`
	FromTitle    string    `json:"from_title,omitempty"`
	FromRuntime  string    `json:"from_runtime,omitempty"`
	ToThreadID   string    `json:"to_thread_id"`
	Text         string    `json:"text"`
	SentAt       time.Time `json:"sent_at"`
	Read         bool      `json:"read"`
	WokeTarget   bool      `json:"woke_target,omitempty"`
}

// PeerMessagesResult is returned by tool.session_messages.
type PeerMessagesResult struct {
	Messages []PeerMessage `json:"messages"`
	Unread   int           `json:"unread"`
}

type sessionCollabState struct {
	mu          sync.Mutex
	claims      map[string]map[string]FileClaim // canonical workspace -> normalized rel path -> claim
	inbox       map[string][]PeerMessage        // threadID -> messages (both sent & received for threadID)
	waiters     map[string]map[chan struct{}]struct{}
	wakesByRun  map[string]int
	wakesTarget map[string][]time.Time
	turns       *turnAttributionTracker
}

func newSessionCollabState() *sessionCollabState {
	return &sessionCollabState{
		claims:      make(map[string]map[string]FileClaim),
		inbox:       make(map[string][]PeerMessage),
		waiters:     make(map[string]map[chan struct{}]struct{}),
		wakesByRun:  make(map[string]int),
		wakesTarget: make(map[string][]time.Time),
		turns:       newTurnAttributionTracker(),
	}
}

func canonicalWorkspaceKey(worktree string) string {
	w := strings.TrimSpace(worktree)
	if w == "" {
		return ""
	}
	return platform.CanonicalPath(w)
}

func normalizeClaimPath(worktree, raw string) (string, error) {
	p := strings.TrimSpace(raw)
	if p == "" {
		return "", fmt.Errorf("%w: empty path", domain.ErrInvalid)
	}
	p = strings.ReplaceAll(p, "\\", "/")
	if filepath.IsAbs(raw) && worktree != "" {
		wt := platform.CanonicalPath(worktree)
		cp := platform.CanonicalPath(raw)
		if rel, err := filepath.Rel(wt, cp); err == nil {
			p = filepath.ToSlash(rel)
		}
	}
	p = strings.TrimPrefix(p, "./")
	p = path.Clean(p)
	if p == ".." || strings.HasPrefix(p, "../") || strings.HasPrefix(p, "/") {
		return "", fmt.Errorf("%w: path %q must be relative to the project workspace", domain.ErrInvalid, raw)
	}
	return p, nil
}

func pathsOverlap(a, b string) bool {
	if a == b || a == "." || b == "." {
		return true
	}
	return strings.HasPrefix(a, b+"/") || strings.HasPrefix(b, a+"/")
}

func (c *sessionCollabState) prune(ws string, isActive func(threadID string) bool) {
	if isActive == nil {
		return
	}
	c.mu.Lock()
	claims := make([]FileClaim, 0, len(c.claims[ws]))
	for _, cl := range c.claims[ws] {
		claims = append(claims, cl)
	}
	c.mu.Unlock()
	active := make(map[string]bool)
	for _, cl := range claims {
		if _, checked := active[cl.ThreadID]; !checked {
			active[cl.ThreadID] = isActive(cl.ThreadID)
		}
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	m := c.claims[ws]
	for _, cl := range claims {
		if !active[cl.ThreadID] && m[cl.Path] == cl {
			delete(m, cl.Path)
		}
	}
	if len(m) == 0 {
		delete(c.claims, ws)
	}
}

func (c *sessionCollabState) ClaimFiles(worktree, threadID, title, runtime string, rawPaths []string, note string, isActive func(string) bool) (ClaimFilesResult, error) {
	ws := canonicalWorkspaceKey(worktree)
	if ws == "" || threadID == "" || len(rawPaths) == 0 {
		return ClaimFilesResult{}, fmt.Errorf("%w: paths are required", domain.ErrInvalid)
	}
	if len(rawPaths) > 64 {
		return ClaimFilesResult{}, fmt.Errorf("%w: too many paths in a single claim (max 64)", domain.ErrInvalid)
	}
	normPaths := make([]string, 0, len(rawPaths))
	seen := make(map[string]bool, len(rawPaths))
	for _, rp := range rawPaths {
		np, err := normalizeClaimPath(worktree, rp)
		if err != nil {
			return ClaimFilesResult{}, err
		}
		if !seen[np] {
			seen[np] = true
			normPaths = append(normPaths, np)
		}
	}
	note = strings.TrimSpace(note)
	if len(note) > 240 {
		note = note[:240]
	}

	c.prune(ws, isActive)
	c.mu.Lock()
	defer c.mu.Unlock()

	m := c.claims[ws]
	var conflicts []FileConflict
	for _, reqPath := range normPaths {
		for claimedPath, cl := range m {
			if cl.ThreadID == threadID {
				continue
			}
			if pathsOverlap(reqPath, claimedPath) {
				conflicts = append(conflicts, FileConflict{
					RequestedPath: reqPath,
					ClaimedPath:   claimedPath,
					OwnerThreadID: cl.ThreadID,
					OwnerTitle:    cl.Title,
					OwnerRuntime:  cl.Runtime,
					Note:          cl.Note,
					ClaimedAt:     cl.ClaimedAt,
				})
			}
		}
	}
	if len(conflicts) > 0 {
		sort.Slice(conflicts, func(i, j int) bool {
			if conflicts[i].RequestedPath != conflicts[j].RequestedPath {
				return conflicts[i].RequestedPath < conflicts[j].RequestedPath
			}
			return conflicts[i].ClaimedPath < conflicts[j].ClaimedPath
		})
		return ClaimFilesResult{
			OK:        false,
			Conflicts: conflicts,
			Hint:      "Another active session owns overlapping file(s). Coordinate with its owner via message_send before editing those paths, or work on non-overlapping files.",
		}, nil
	}

	if m == nil {
		m = make(map[string]FileClaim, len(normPaths))
		c.claims[ws] = m
	}
	now := time.Now().UTC()
	for _, np := range normPaths {
		m[np] = FileClaim{
			ThreadID:  threadID,
			Title:     title,
			Runtime:   runtime,
			Path:      np,
			Note:      note,
			ClaimedAt: now,
		}
	}
	if c.turns != nil {
		c.turns.RecordClaim(worktree, threadID, normPaths)
	}
	return ClaimFilesResult{
		OK:      true,
		Claimed: c.threadClaimsLocked(ws, threadID),
	}, nil
}

func (c *sessionCollabState) threadClaimsLocked(ws, threadID string) []string {
	var out []string
	for p, cl := range c.claims[ws] {
		if cl.ThreadID == threadID {
			out = append(out, p)
		}
	}
	sort.Strings(out)
	return out
}

func (c *sessionCollabState) ReleaseFiles(worktree, threadID string, rawPaths []string) ReleaseFilesResult {
	ws := canonicalWorkspaceKey(worktree)
	c.mu.Lock()
	defer c.mu.Unlock()
	m := c.claims[ws]
	if len(m) == 0 {
		return ReleaseFilesResult{}
	}
	var released []string
	if len(rawPaths) == 0 {
		for p, cl := range m {
			if cl.ThreadID == threadID {
				delete(m, p)
				released = append(released, p)
			}
		}
	} else {
		for _, rp := range rawPaths {
			np, err := normalizeClaimPath(worktree, rp)
			if err != nil {
				continue
			}
			if cl, ok := m[np]; ok && cl.ThreadID == threadID {
				delete(m, np)
				released = append(released, np)
			}
		}
	}
	if len(m) == 0 {
		delete(c.claims, ws)
	}
	sort.Strings(released)
	return ReleaseFilesResult{
		Released:  released,
		Remaining: c.threadClaimsLocked(ws, threadID),
	}
}

func (c *sessionCollabState) ReleaseAllForThread(threadID string) {
	if threadID == "" {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	for ws, m := range c.claims {
		for p, cl := range m {
			if cl.ThreadID == threadID {
				delete(m, p)
			}
		}
		if len(m) == 0 {
			delete(c.claims, ws)
		}
	}
}

func (c *sessionCollabState) ClaimsByThread(worktree string, isActive func(string) bool) map[string][]string {
	ws := canonicalWorkspaceKey(worktree)
	c.prune(ws, isActive)
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make(map[string][]string)
	for p, cl := range c.claims[ws] {
		out[cl.ThreadID] = append(out[cl.ThreadID], p)
	}
	for tid := range out {
		sort.Strings(out[tid])
	}
	return out
}

func (c *sessionCollabState) SendPeerMessage(msg PeerMessage) PeerMessage {
	if msg.ID == "" {
		msg.ID = domain.ID()
	}
	if msg.SentAt.IsZero() {
		msg.SentAt = time.Now().UTC()
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	// Store in both sender's and recipient's logs so either side can read bilateral history.
	senderCopy := msg
	senderCopy.Read = true
	c.appendMsgLocked(msg.FromThreadID, senderCopy)
	recipCopy := msg
	recipCopy.Read = false
	c.appendMsgLocked(msg.ToThreadID, recipCopy)
	// Notify any waiting long-pollers on recipient.
	for ch := range c.waiters[msg.ToThreadID] {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
	return recipCopy
}

func (c *sessionCollabState) appendMsgLocked(threadID string, msg PeerMessage) {
	list := append(c.inbox[threadID], msg)
	if len(list) > maxPeerMessagesPerThread {
		list = list[len(list)-maxPeerMessagesPerThread:]
	}
	c.inbox[threadID] = list
}

func (c *sessionCollabState) ReadPeerMessages(threadID, peerThreadID string, unreadOnly bool) PeerMessagesResult {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.readLocked(threadID, peerThreadID, unreadOnly)
}

func (c *sessionCollabState) readLocked(threadID, peerThreadID string, unreadOnly bool) PeerMessagesResult {
	list := c.inbox[threadID]
	var out []PeerMessage
	unread := 0
	for i := range list {
		m := &list[i]
		if peerThreadID != "" && m.FromThreadID != peerThreadID && m.ToThreadID != peerThreadID {
			continue
		}
		if unreadOnly {
			if m.ToThreadID != threadID || m.Read {
				continue
			}
			out = append(out, *m)
			m.Read = true
		} else {
			out = append(out, *m)
			if m.ToThreadID == threadID && !m.Read {
				m.Read = true
			}
		}
	}
	for _, m := range list {
		if m.ToThreadID == threadID && !m.Read {
			unread++
		}
	}
	if out == nil {
		out = []PeerMessage{}
	}
	return PeerMessagesResult{Messages: out, Unread: unread}
}

func (c *sessionCollabState) WaitPeerMessages(ctx context.Context, threadID, peerThreadID string, wait time.Duration) PeerMessagesResult {
	if wait > maxPeerWaitDuration {
		wait = maxPeerWaitDuration
	}
	c.mu.Lock()
	res := c.readLocked(threadID, peerThreadID, true)
	if len(res.Messages) > 0 || wait <= 0 {
		c.mu.Unlock()
		return res
	}
	ch := make(chan struct{}, 1)
	if c.waiters[threadID] == nil {
		c.waiters[threadID] = make(map[chan struct{}]struct{}, 2)
	}
	c.waiters[threadID][ch] = struct{}{}
	c.mu.Unlock()

	defer func() {
		c.mu.Lock()
		delete(c.waiters[threadID], ch)
		if len(c.waiters[threadID]) == 0 {
			delete(c.waiters, threadID)
		}
		c.mu.Unlock()
	}()

	timer := time.NewTimer(wait)
	defer timer.Stop()
	for {
		select {
		case <-ch:
			c.mu.Lock()
			res = c.readLocked(threadID, peerThreadID, true)
			c.mu.Unlock()
			if len(res.Messages) > 0 {
				return res
			}
		case <-timer.C:
			return PeerMessagesResult{Messages: []PeerMessage{}}
		case <-ctx.Done():
			return PeerMessagesResult{Messages: []PeerMessage{}}
		}
	}
}

func (c *sessionCollabState) ConsumeUnread(threadID string) []PeerMessage {
	c.mu.Lock()
	defer c.mu.Unlock()
	res := c.readLocked(threadID, "", true)
	return res.Messages
}

func (c *sessionCollabState) AllowPeerWake(fromRunID, toThreadID string) bool {
	now := time.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	if fromRunID != "" && c.wakesByRun[fromRunID] >= maxPeerWakesPerRun {
		return false
	}
	cutoff := now.Add(-time.Minute)
	recent := c.wakesTarget[toThreadID][:0]
	for _, ts := range c.wakesTarget[toThreadID] {
		if ts.After(cutoff) {
			recent = append(recent, ts)
		}
	}
	if len(recent) >= maxPeerWakesPerTargetMin {
		c.wakesTarget[toThreadID] = recent
		return false
	}
	if fromRunID != "" {
		c.wakesByRun[fromRunID]++
	}
	c.wakesTarget[toThreadID] = append(recent, now)
	return true
}

func (c *sessionCollabState) ClearRunWakeBudget(runID string) {
	if runID == "" {
		return
	}
	c.mu.Lock()
	delete(c.wakesByRun, runID)
	c.mu.Unlock()
}

func (c *sessionCollabState) BeginTurnRun(worktree, threadID, runID string) {
	if c == nil || c.turns == nil {
		return
	}
	ws := canonicalWorkspaceKey(worktree)
	var initialClaims []string
	if ws != "" && threadID != "" {
		c.mu.Lock()
		initialClaims = c.threadClaimsLocked(ws, threadID)
		c.mu.Unlock()
	}
	c.turns.BeginRun(worktree, threadID, runID, initialClaims)
}

func (c *sessionCollabState) ObserveTurnUpdate(runID string, u agent.Update) {
	if c == nil || c.turns == nil {
		return
	}
	c.turns.ObserveUpdate(runID, u)
}

func (c *sessionCollabState) FinalizeTurnChanges(runID string, raw domain.TurnChanges) (domain.TurnChanges, bool) {
	if c == nil || c.turns == nil {
		return raw, false
	}
	return c.turns.FinalizeTurnChanges(runID, raw)
}

func (c *sessionCollabState) ObservedWritePaths(runID string) []string {
	if c == nil || c.turns == nil {
		return nil
	}
	return c.turns.ObservedWritePaths(runID)
}

func (c *sessionCollabState) AbortTurnRun(runID string) {
	if c == nil || c.turns == nil {
		return
	}
	c.turns.AbortRun(runID)
}

// isThreadActive returns true if threadID currently has a live lease / active run.
func (a *App) isThreadActive(threadID string) bool {
	return a.isThreadActiveContext(context.Background(), threadID)
}

func (a *App) isThreadActiveContext(ctx context.Context, threadID string) bool {
	if threadID == "" || a.db == nil {
		return false
	}
	leased, err := a.db.IsLeasedContext(ctx, threadID)
	return leased || err != nil
}

// appendSharedWorkspaceContext prepends a compact coordination notice ONLY when
// (a) another sibling session is actively running in the same directory, OR
// (b) unread peer messages are waiting for this session.
// Solo sessions receive zero extra prompt tokens.
func (a *App) appendSharedWorkspaceContext(ctx context.Context, t domain.Thread, input string) string {
	if a.collab == nil || a.db == nil || t.ProjectID == "" {
		return input
	}
	unread := a.collab.ConsumeUnread(t.ID)

	wsKey := canonicalWorkspaceKey(t.Worktree)
	var activePeers []string
	if wsKey != "" {
		if snap, err := a.db.Snapshot(ctx, t.ID); err == nil {
			activeRunByThread := make(map[string]domain.Run, len(snap.Runs))
			for _, r := range snap.Runs {
				if r.State == domain.Running || r.State == domain.Dispatching || r.State == domain.Cancelling {
					activeRunByThread[r.ThreadID] = r
				}
			}
			claims := a.collab.ClaimsByThread(t.Worktree, func(id string) bool {
				return a.isThreadActiveContext(ctx, id)
			})
			for _, other := range snap.Threads {
				if other.ID == t.ID || other.ProjectID != t.ProjectID {
					continue
				}
				if canonicalWorkspaceKey(other.Worktree) != wsKey {
					continue
				}
				ar, running := activeRunByThread[other.ID]
				if !running && len(claims[other.ID]) == 0 {
					continue
				}
				label := strings.TrimSpace(other.Title)
				if label == "" {
					label = other.ID
				}
				part := fmt.Sprintf("- %s (thread_id=%q, runtime=%s, state=running)", label, other.ID, other.Runtime)
				if files := claims[other.ID]; len(files) > 0 {
					part += fmt.Sprintf(" — claimed files: [%s]", strings.Join(files, ", "))
				} else if q := strings.TrimSpace(ar.Input); q != "" {
					part += fmt.Sprintf(" — working on: %q", truncateRunes(strings.Join(strings.Fields(q), " "), 90))
				}
				activePeers = append(activePeers, part)
			}
		}
	}

	if len(activePeers) == 0 && len(unread) == 0 {
		return input
	}

	var b strings.Builder
	b.WriteString("<kephal_shared_workspace>\n")
	if len(activePeers) > 0 {
		b.WriteString("Other Kephal sessions are running concurrently in this same project directory (shared workspace, not isolated worktrees):\n")
		for _, line := range activePeers {
			b.WriteString(line)
			b.WriteByte('\n')
		}
		fmt.Fprintf(&b, "Before editing files, call %[1]s.session_claim_files to reserve your target paths (and %[1]s.session_release_files when done) so concurrent sessions do not overwrite each other. Use %[1]s.thread_list, %[1]s.message_send, and %[1]s.session_messages to coordinate bilaterally with sibling sessions.\n", domain.BuiltinWorkspaceMCPID)
	}
	if len(unread) > 0 {
		b.WriteString("Unread messages from sibling sessions in this project:\n")
		for _, m := range unread {
			sender := strings.TrimSpace(m.FromTitle)
			if sender == "" {
				sender = m.FromThreadID
			}
			fmt.Fprintf(&b, "- From %s (thread_id=%q, runtime=%s): %s\n", sender, m.FromThreadID, m.FromRuntime, strings.TrimSpace(m.Text))
		}
		fmt.Fprintf(&b, "Reply via %s.message_send if coordination is needed.\n", domain.BuiltinWorkspaceMCPID)
	}
	b.WriteString("</kephal_shared_workspace>\n\n")
	b.WriteString(input)
	return b.String()
}
