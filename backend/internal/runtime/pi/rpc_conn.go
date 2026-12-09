package pi

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/platform"
	"kephal/internal/runtime/stdio"
	"kephal/internal/sandbox"
)

// Pi headless RPC transport (`pi --mode rpc`).
//
// Commands are JSONL objects with `type` and optional `id` written to stdin.
// Responses (`type: "response"`), session events (`agent_start`, `message_update`,
// `tool_execution_*`, `agent_end`, `agent_settled`, ...), and extension UI
// requests (`type: "extension_ui_request"`) arrive as LF-delimited JSONL on stdout.

type rpcError struct {
	Command string
	Message string
}

func (e *rpcError) Error() string {
	msg := strings.TrimSpace(e.Message)
	if msg == "" {
		msg = "unknown error"
	}
	if e.Command != "" {
		return fmt.Sprintf("Pi RPC %s failed: %s", e.Command, msg)
	}
	return "Pi RPC error: " + msg
}

func isSessionNotFound(err error) bool {
	if err == nil {
		return false
	}
	low := strings.ToLower(err.Error())
	return strings.Contains(low, "session not found") ||
		strings.Contains(low, "session file not found") ||
		strings.Contains(low, "no such file") ||
		strings.Contains(low, "enoent") ||
		strings.Contains(low, "does not exist")
}

type rpcEnvelope struct {
	ID      string          `json:"id,omitempty"`
	Type    string          `json:"type"`
	Command string          `json:"command,omitempty"`
	Success bool            `json:"success,omitempty"`
	Data    json.RawMessage `json:"data,omitempty"`
	Error   string          `json:"error,omitempty"`
	Method  string          `json:"method,omitempty"`
	Raw     json.RawMessage `json:"-"`
}

type rpcModel struct {
	ID               string             `json:"id"`
	Name             string             `json:"name"`
	API              string             `json:"api"`
	Provider         string             `json:"provider"`
	Reasoning        bool               `json:"reasoning"`
	ThinkingLevelMap map[string]*string `json:"thinkingLevelMap,omitempty"`
	ContextWindow    int64              `json:"contextWindow"`
	MaxTokens        int64              `json:"maxTokens"`
	Input            []string           `json:"input"`
}

func (m rpcModel) QualifiedID() string {
	p := strings.TrimSpace(m.Provider)
	id := strings.TrimSpace(m.ID)
	if p == "" {
		return id
	}
	if id == "" {
		return p
	}
	return p + "/" + id
}

type rpcSessionState struct {
	Model                 *rpcModel `json:"model,omitempty"`
	ThinkingLevel         string    `json:"thinkingLevel"`
	IsStreaming           bool      `json:"isStreaming"`
	IsCompacting          bool      `json:"isCompacting"`
	SteeringMode          string    `json:"steeringMode"`
	FollowUpMode          string    `json:"followUpMode"`
	SessionFile           string    `json:"sessionFile,omitempty"`
	SessionID             string    `json:"sessionId"`
	SessionName           string    `json:"sessionName,omitempty"`
	AutoCompactionEnabled bool      `json:"autoCompactionEnabled"`
	MessageCount          int       `json:"messageCount"`
	PendingMessageCount   int       `json:"pendingMessageCount"`
}

func (s rpcSessionState) SessionRef() string {
	if f := strings.TrimSpace(s.SessionFile); f != "" {
		return f
	}
	return strings.TrimSpace(s.SessionID)
}

func (s rpcSessionState) ModelID() string {
	if s.Model == nil {
		return ""
	}
	return s.Model.QualifiedID()
}

type rpcConn struct {
	threadKey string
	launchSig string

	proc      *stdio.Process
	life      context.Context
	closeLife context.CancelFunc
	dead      chan struct{}
	lastErr   atomic.Value // error

	nextID atomic.Int64

	mu      sync.Mutex
	waiters map[string]chan rpcEnvelope
	inbox   *rpcInbox
	state   rpcSessionState

	// sessionRef is the active Pi sessionFile (or sessionId when in-memory),
	// owned by whichever turn holds the connection.
	sessionRef string

	// Pool-owned fields guarded by rpcPool.mu.
	inUse          bool
	evictOnRelease bool
	lastUsed       time.Time
	timer          *time.Timer
	closeOnce      sync.Once
}

func openRPCConn(ctx context.Context, threadKey, launchSig string, sb *sandbox.Policy, resolved platform.ResolvedExecutable, cwd string, args, env []string) (*rpcConn, error) {
	full := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	full = append(full, resolved.PrefixArgs...)
	full = append(full, args...)
	life, closeLife := context.WithCancel(context.Background())
	proc, err := stdio.OpenSandboxed(life, sb, resolved.Path, cwd, full, env)
	if err != nil {
		closeLife()
		return nil, err
	}
	c := &rpcConn{
		threadKey: threadKey,
		launchSig: launchSig,
		proc:      proc,
		life:      life,
		closeLife: closeLife,
		dead:      make(chan struct{}),
		waiters:   make(map[string]chan rpcEnvelope),
	}
	go c.pump()
	initCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	st, err := c.getState(initCtx)
	if err != nil {
		c.close()
		return nil, fmt.Errorf("Pi RPC initialize (get_state) failed: %w", err)
	}
	c.setState(st)
	c.sessionRef = st.SessionRef()
	return c, nil
}

type rpcInbox struct {
	mu       sync.Mutex
	queue    []rpcEnvelope
	ready    chan struct{}
	detached bool
	eofSeen  bool
}

func newRPCInbox() *rpcInbox {
	return &rpcInbox{ready: make(chan struct{}, 1)}
}

func (in *rpcInbox) signal() {
	select {
	case in.ready <- struct{}{}:
	default:
	}
}

func (in *rpcInbox) push(env rpcEnvelope) bool {
	in.mu.Lock()
	if in.detached || in.eofSeen {
		in.mu.Unlock()
		return false
	}
	in.queue = append(in.queue, env)
	in.mu.Unlock()
	in.signal()
	return true
}

func (in *rpcInbox) eof() {
	in.mu.Lock()
	in.eofSeen = true
	in.mu.Unlock()
	in.signal()
}

func (in *rpcInbox) detach(onIdle func(rpcEnvelope)) {
	in.mu.Lock()
	if in.detached {
		in.mu.Unlock()
		return
	}
	in.detached = true
	rem := in.queue
	in.queue = nil
	in.mu.Unlock()
	for _, env := range rem {
		onIdle(env)
	}
}

func (in *rpcInbox) next() (env rpcEnvelope, hasMsg bool, closed bool) {
	in.mu.Lock()
	if len(in.queue) == 0 {
		closed = in.eofSeen || in.detached
		in.mu.Unlock()
		return rpcEnvelope{}, false, closed
	}
	env = in.queue[0]
	in.queue[0] = rpcEnvelope{}
	in.queue = in.queue[1:]
	more := len(in.queue) > 0 || in.eofSeen
	if len(in.queue) == 0 {
		in.queue = nil
	}
	in.mu.Unlock()
	if more {
		in.signal()
	}
	return env, true, false
}

func (in *rpcInbox) drain() []rpcEnvelope {
	in.mu.Lock()
	out := in.queue
	in.queue = nil
	eof := in.eofSeen
	in.mu.Unlock()
	if eof {
		in.signal()
	}
	return out
}

func (c *rpcConn) pump() {
	defer func() {
		c.mu.Lock()
		in := c.inbox
		c.inbox = nil
		c.mu.Unlock()
		if in != nil {
			in.eof()
		}
		close(c.dead)
	}()
	for pkt := range c.proc.Packets {
		if pkt.Err != nil {
			c.lastErr.Store(pkt.Err)
			continue
		}
		rpcTrace("<<", pkt.JSON)
		var env rpcEnvelope
		if err := json.UnmarshalNoCopy(pkt.JSON, &env); err != nil {
			continue
		}
		env.Raw = pkt.JSON
		if env.Type == "response" {
			if env.ID == "" {
				continue
			}
			c.mu.Lock()
			w := c.waiters[env.ID]
			delete(c.waiters, env.ID)
			c.mu.Unlock()
			if w != nil {
				w <- env
			}
			continue
		}
		c.observe(env)
		c.mu.Lock()
		in := c.inbox
		c.mu.Unlock()
		if in == nil || !in.push(env) {
			c.answerIdle(env)
		}
	}
}

func (c *rpcConn) observe(env rpcEnvelope) {
	if env.Type != "thinking_level_changed" {
		return
	}
	var ev struct {
		Level string `json:"level"`
	}
	if json.UnmarshalNoCopy(env.Raw, &ev) == nil && strings.TrimSpace(ev.Level) != "" {
		c.mu.Lock()
		c.state.ThinkingLevel = strings.TrimSpace(ev.Level)
		c.mu.Unlock()
	}
}

func (c *rpcConn) answerIdle(env rpcEnvelope) {
	if env.Type != "extension_ui_request" || env.ID == "" {
		return
	}
	switch env.Method {
	case "select", "confirm", "input", "editor":
		_ = c.respondUI(env.ID, map[string]any{"cancelled": true})
	}
}

func (c *rpcConn) setState(st rpcSessionState) {
	c.mu.Lock()
	c.state = st
	c.mu.Unlock()
}

func (c *rpcConn) snapshot() rpcSessionState {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.state
}

func (c *rpcConn) attach() (*rpcInbox, func()) {
	c.mu.Lock()
	in := newRPCInbox()
	select {
	case <-c.dead:
		c.mu.Unlock()
		in.eof()
		return in, func() {}
	default:
	}
	prev := c.inbox
	c.inbox = in
	c.mu.Unlock()
	if prev != nil {
		prev.detach(c.answerIdle)
	}
	var once sync.Once
	return in, func() {
		once.Do(func() {
			c.mu.Lock()
			if c.inbox == in {
				c.inbox = nil
			}
			c.mu.Unlock()
			in.detach(c.answerIdle)
		})
	}
}

func (c *rpcConn) call(ctx context.Context, cmdType string, fields map[string]any, out any) error {
	id := "req-" + strconv.FormatInt(c.nextID.Add(1), 10)
	waiter := make(chan rpcEnvelope, 1)
	c.mu.Lock()
	c.waiters[id] = waiter
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		delete(c.waiters, id)
		c.mu.Unlock()
	}()

	payload := make(map[string]any, len(fields)+2)
	for k, v := range fields {
		payload[k] = v
	}
	payload["id"] = id
	payload["type"] = cmdType

	rpcTrace(">>", payload)
	if err := c.proc.WriteContext(ctx, payload); err != nil {
		return fmt.Errorf("write %s: %w", cmdType, err)
	}
	select {
	case resp := <-waiter:
		if !resp.Success {
			return &rpcError{Command: firstNonEmpty(resp.Command, cmdType), Message: resp.Error}
		}
		if out != nil && len(resp.Data) > 0 && string(resp.Data) != "null" {
			if err := json.Unmarshal(resp.Data, out); err != nil {
				return fmt.Errorf("decode %s response: %w", cmdType, err)
			}
		}
		return nil
	case <-c.dead:
		return c.exitError(cmdType)
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (c *rpcConn) respondUI(reqID string, fields map[string]any) error {
	payload := make(map[string]any, len(fields)+2)
	for k, v := range fields {
		payload[k] = v
	}
	payload["type"] = "extension_ui_response"
	payload["id"] = reqID
	rpcTrace(">>", payload)
	return c.proc.Write(payload)
}

func (c *rpcConn) getState(ctx context.Context) (rpcSessionState, error) {
	var st rpcSessionState
	if err := c.call(ctx, "get_state", nil, &st); err != nil {
		return st, err
	}
	c.setState(st)
	return st, nil
}

func (c *rpcConn) getAvailableModels(ctx context.Context) ([]rpcModel, error) {
	var resp struct {
		Models []rpcModel `json:"models"`
	}
	if err := c.call(ctx, "get_available_models", nil, &resp); err != nil {
		return nil, err
	}
	return resp.Models, nil
}

type rpcSlashCommand struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Source      string `json:"source"`
	SourceInfo  struct {
		Path  string `json:"path"`
		Scope string `json:"scope"`
	} `json:"sourceInfo"`
}

func (c *rpcConn) getCommands(ctx context.Context) ([]rpcSlashCommand, error) {
	var resp struct {
		Commands []rpcSlashCommand `json:"commands"`
	}
	if err := c.call(ctx, "get_commands", nil, &resp); err != nil {
		return nil, err
	}
	return resp.Commands, nil
}

func (c *rpcConn) alive() bool {
	select {
	case <-c.dead:
		return false
	default:
		return true
	}
}

func (c *rpcConn) exitError(op string) error {
	if v := c.lastErr.Load(); v != nil {
		if err, ok := v.(error); ok && err != nil {
			return fmt.Errorf("Pi RPC failed during %s: %w", op, err)
		}
	}
	waitErr := c.proc.Wait()
	if waitErr != nil {
		return fmt.Errorf("Pi RPC exited during %s: %w", op, waitErr)
	}
	return errors.New("Pi RPC process closed unexpectedly during " + op)
}

func (c *rpcConn) kill() {
	c.closeLife()
	c.proc.Kill()
}

func (c *rpcConn) close() {
	c.closeOnce.Do(func() {
		c.closeLife()
		c.proc.Close()
		<-c.dead
	})
}

var (
	rpcTraceOnce sync.Once
	rpcTraceFile *os.File
	rpcTraceMu   sync.Mutex
)

func rpcTrace(dir string, payload any) {
	rpcTraceOnce.Do(func() {
		if p := strings.TrimSpace(os.Getenv("KEPHAL_PI_RPC_TRACE")); p != "" {
			if f, err := os.OpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600); err == nil {
				rpcTraceFile = f
			}
		}
	})
	if rpcTraceFile == nil {
		return
	}
	var line []byte
	switch v := payload.(type) {
	case json.RawMessage:
		line = v
	case []byte:
		line = v
	default:
		line, _ = json.Marshal(v)
	}
	rpcTraceMu.Lock()
	_, _ = fmt.Fprintf(rpcTraceFile, "%s %s %s\n", time.Now().Format("15:04:05.000"), dir, line)
	rpcTraceMu.Unlock()
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
