package agy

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

// ACP (Agent Client Protocol) transport for `agy acp`.
//
// AGY's print-mode `--output-format stream-json` reports only a `thinking_tokens` count and
// never the thought text, so reasoning could not be shown. The ACP server streams
// `agent_thought_chunk` updates with the full text, plus first-class tool calls, permission
// requests and per-session configuration (model, thinking level, mode), so Kephal now
// speaks ACP to AGY. This file is the JSON-RPC 2.0 connection; acp.go is the adapter.

const acpProtocolVersion = 1

// rpcMsg is one JSON-RPC 2.0 frame in either direction.
type rpcMsg struct {
	JSONRPC string          `json:"jsonrpc,omitempty"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *acpError       `json:"error,omitempty"`
}

// acpError is a JSON-RPC error returned by the agent.
type acpError struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data,omitempty"`
}

func (e *acpError) Error() string {
	msg := strings.TrimSpace(e.Message)
	if d := strings.TrimSpace(string(e.Data)); d != "" && d != "null" {
		msg += " " + d
	}
	return fmt.Sprintf("AGY ACP error %d: %s", e.Code, msg)
}

const (
	rpcResourceNotFound = -32002
	rpcMethodNotFound   = -32601
	rpcInternalError    = -32603
)

func isMethodNotFound(err error) bool {
	var ae *acpError
	return errors.As(err, &ae) && ae.Code == rpcMethodNotFound
}

// isSessionNotFound reports whether an ACP RPC error definitively means the requested
// conversation/session does not exist locally (as opposed to transient auth/IO failures).
func isSessionNotFound(err error) bool {
	var ae *acpError
	if !errors.As(err, &ae) {
		return false
	}
	if ae.Code == rpcResourceNotFound {
		return true
	}
	msg := strings.ToLower(ae.Message + " " + string(ae.Data))
	return strings.Contains(msg, "session not found") ||
		strings.Contains(msg, "unknown session") ||
		strings.Contains(msg, "conversation not found") ||
		(strings.Contains(msg, "trajectory") && strings.Contains(msg, "not found"))
}

// acpSessionState mirrors the session's live configuration (from session/new, resume,
// set_config_option responses and config_option_update / current_mode_update notices).
type acpSessionState struct {
	hasConfigOptions     bool
	model, thought, mode string
	modelOptions         map[string]bool
	thoughtOptions       map[string]bool // nil when the model has no thinking-level option
	modeOptions          map[string]bool
	contextUsed          int64
	contextSize          int64
}

// modelCatalogUnavailable reports whether the ACP server returned configOptions (e.g. only
// "mode") without any available models. AGY enters this degraded state when its startup
// loadCodeAssist / model-catalog fetch fails over the network; sending session/prompt on
// such a process stalls and then fails with "failed to construct executor: unknown model key".
func (s acpSessionState) modelCatalogUnavailable() bool {
	return s.hasConfigOptions && strings.TrimSpace(s.model) == "" && len(s.modelOptions) == 0
}

// acpConn is one `agy acp` process speaking JSON-RPC over stdio. A single reader goroutine
// routes responses to their callers and forwards notifications / agent requests to the
// turn currently attached; between turns agent requests are answered conservatively.
type acpConn struct {
	threadKey string
	launchSig string

	proc      *stdio.Process
	life      context.Context
	closeLife context.CancelFunc
	dead      chan struct{}
	lastErr   atomic.Value // error

	nextID atomic.Int64

	mu      sync.Mutex
	waiters map[string]chan rpcMsg
	inbox   *acpInbox
	state   acpSessionState

	// sessionID is owned by whichever turn currently holds the connection.
	sessionID string

	// Pool-owned fields guarded by acpPool.mu.
	inUse          bool
	evictOnRelease bool
	lastUsed       time.Time
	timer          *time.Timer
	closeOnce      sync.Once
}

// openACPConn starts `agy acp` and completes the ACP initialize handshake.
func openACPConn(ctx context.Context, threadKey, launchSig string, sb *sandbox.Policy, resolved platform.ResolvedExecutable, cwd string, args, env []string) (*acpConn, error) {
	full := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	full = append(full, resolved.PrefixArgs...)
	full = append(full, args...)
	life, closeLife := context.WithCancel(context.Background())
	proc, err := stdio.OpenSandboxed(life, sb, resolved.Path, cwd, full, env)
	if err != nil {
		closeLife()
		return nil, err
	}
	c := &acpConn{
		threadKey: threadKey,
		launchSig: launchSig,
		proc:      proc,
		life:      life,
		closeLife: closeLife,
		dead:      make(chan struct{}),
		waiters:   make(map[string]chan rpcMsg),
	}
	go c.pump()
	initCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	var init struct {
		ProtocolVersion int `json:"protocolVersion"`
	}
	if err := c.call(initCtx, "initialize", map[string]any{
		"protocolVersion": acpProtocolVersion,
		"clientCapabilities": map[string]any{
			"fs":       map[string]bool{"readTextFile": false, "writeTextFile": false},
			"terminal": false,
		},
		"clientInfo": map[string]string{"name": "kephal", "title": "Kephal"},
	}, &init); err != nil {
		c.close()
		return nil, fmt.Errorf("AGY ACP initialize failed: %w", err)
	}
	if init.ProtocolVersion != 0 && init.ProtocolVersion != acpProtocolVersion {
		c.close()
		return nil, fmt.Errorf("AGY ACP protocol version %d is not supported", init.ProtocolVersion)
	}
	return c, nil
}

func idKey(raw json.RawMessage) string {
	s := strings.TrimSpace(string(raw))
	if unq, err := strconv.Unquote(s); err == nil {
		return unq
	}
	return s
}

type acpInbox struct {
	mu       sync.Mutex
	queue    []rpcMsg
	ready    chan struct{}
	detached bool
	eofSeen  bool
}

func newACPInbox() *acpInbox {
	return &acpInbox{ready: make(chan struct{}, 1)}
}

func (in *acpInbox) signal() {
	select {
	case in.ready <- struct{}{}:
	default:
	}
}

func (in *acpInbox) push(m rpcMsg) bool {
	in.mu.Lock()
	if in.detached || in.eofSeen {
		in.mu.Unlock()
		return false
	}
	in.queue = append(in.queue, m)
	in.mu.Unlock()
	in.signal()
	return true
}

func (in *acpInbox) eof() {
	in.mu.Lock()
	in.eofSeen = true
	in.mu.Unlock()
	in.signal()
}

func (in *acpInbox) detach(onIdle func(rpcMsg)) {
	in.mu.Lock()
	if in.detached {
		in.mu.Unlock()
		return
	}
	in.detached = true
	rem := in.queue
	in.queue = nil
	in.mu.Unlock()
	for _, m := range rem {
		onIdle(m)
	}
}

func (in *acpInbox) next() (m rpcMsg, hasMsg bool, closed bool) {
	in.mu.Lock()
	if len(in.queue) == 0 {
		closed = in.eofSeen || in.detached
		in.mu.Unlock()
		return rpcMsg{}, false, closed
	}
	m = in.queue[0]
	in.queue[0] = rpcMsg{}
	in.queue = in.queue[1:]
	more := len(in.queue) > 0 || in.eofSeen
	if len(in.queue) == 0 {
		in.queue = nil
	}
	in.mu.Unlock()
	if more {
		in.signal()
	}
	return m, true, false
}

func (in *acpInbox) drain() []rpcMsg {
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

func (c *acpConn) pump() {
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
		acpTrace("<<", pkt.JSON)
		var m rpcMsg
		if err := json.UnmarshalNoCopy(pkt.JSON, &m); err != nil {
			continue
		}
		if m.Method == "" {
			if len(m.ID) == 0 {
				continue
			}
			key := idKey(m.ID)
			c.mu.Lock()
			w := c.waiters[key]
			delete(c.waiters, key)
			c.mu.Unlock()
			if w != nil {
				w <- m
			}
			continue
		}
		c.observe(m)
		c.mu.Lock()
		in := c.inbox
		c.mu.Unlock()
		if in == nil || !in.push(m) {
			c.answerIdle(m)
		}
	}
}

// answerIdle replies to an agent request that arrived while no turn was listening.
func (c *acpConn) answerIdle(m rpcMsg) {
	if len(m.ID) == 0 {
		return
	}
	switch m.Method {
	case "session/request_permission":
		_ = c.respond(m.ID, map[string]any{"outcome": map[string]string{"outcome": "cancelled"}})
		return
	case "session/request_user_input", "session/ask_question", "ask_question", "item/tool/requestUserInput":
		_ = c.respond(m.ID, map[string]any{"answers": map[string]any{}, "cancelled": true})
		return
	}
	_ = c.respondError(m.ID, rpcMethodNotFound, "Method not supported by Kephal: "+m.Method)
}

// observe folds configuration notices into the session state before routing.
func (c *acpConn) observe(m rpcMsg) {
	if m.Method != "session/update" {
		return
	}
	var env struct {
		Update json.RawMessage `json:"update"`
	}
	if json.UnmarshalNoCopy(m.Params, &env) != nil || len(env.Update) == 0 {
		return
	}
	var head struct {
		Kind string `json:"sessionUpdate"`
	}
	if json.UnmarshalNoCopy(env.Update, &head) != nil {
		return
	}
	switch head.Kind {
	case "config_option_update":
		var u struct {
			ConfigOptions json.RawMessage `json:"configOptions"`
		}
		if json.UnmarshalNoCopy(env.Update, &u) == nil {
			c.applyConfigOptions(u.ConfigOptions)
		}
	case "current_mode_update":
		var u struct {
			CurrentModeID string `json:"currentModeId"`
		}
		if json.Unmarshal(env.Update, &u) == nil {
			if id := strings.TrimSpace(u.CurrentModeID); id != "" {
				c.mu.Lock()
				c.state.mode = id
				c.mu.Unlock()
			}
		}
	case "usage_update":
		var u struct {
			Used int64 `json:"used"`
			Size int64 `json:"size"`
		}
		if json.UnmarshalNoCopy(env.Update, &u) == nil {
			c.mu.Lock()
			if u.Used > 0 {
				c.state.contextUsed = u.Used
			}
			if u.Size > 0 {
				c.state.contextSize = u.Size
			}
			c.mu.Unlock()
		}
	}
}

type acpConfigOption struct {
	ID           string `json:"id"`
	Category     string `json:"category"`
	CurrentValue string `json:"currentValue"`
	Options      []struct {
		Value   string `json:"value"`
		Options []struct {
			Value string `json:"value"`
		} `json:"options"`
	} `json:"options"`
}

// applyConfigOptions replaces the known model / thought_level / mode selections.
func (c *acpConn) applyConfigOptions(raw json.RawMessage) {
	var rawOpts []json.RawMessage
	if len(raw) == 0 || json.Unmarshal(raw, &rawOpts) != nil || len(rawOpts) == 0 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.state.hasConfigOptions = true
	sawThought := false
	for _, item := range rawOpts {
		var o acpConfigOption
		if json.Unmarshal(item, &o) != nil {
			continue
		}
		values := make(map[string]bool, len(o.Options))
		for _, v := range o.Options {
			if s := strings.TrimSpace(v.Value); s != "" {
				values[s] = true
			}
			for _, nested := range v.Options {
				if s := strings.TrimSpace(nested.Value); s != "" {
					values[s] = true
				}
			}
		}
		if len(values) == 0 {
			values = nil
		}
		cur := strings.TrimSpace(o.CurrentValue)
		switch firstNonEmpty(o.Category, o.ID) {
		case "model":
			c.state.model, c.state.modelOptions = cur, values
		case "thought_level":
			sawThought = true
			c.state.thought, c.state.thoughtOptions = cur, values
		case "mode":
			c.state.mode, c.state.modeOptions = cur, values
		}
	}
	if !sawThought {
		// Orchestrator models drop the thinking-level option entirely.
		c.state.thought, c.state.thoughtOptions = "", nil
	}
}

// applySessionResult reads the configuration a session/new|resume|load result carries.
func (c *acpConn) applySessionResult(raw json.RawMessage) {
	var r struct {
		ConfigOptions json.RawMessage `json:"configOptions"`
		Modes         struct {
			CurrentModeID string `json:"currentModeId"`
		} `json:"modes"`
	}
	if json.Unmarshal(raw, &r) != nil {
		return
	}
	c.applyConfigOptions(r.ConfigOptions)
	if id := strings.TrimSpace(r.Modes.CurrentModeID); id != "" {
		c.mu.Lock()
		if c.state.mode == "" {
			c.state.mode = id
		}
		c.mu.Unlock()
	}
}

func (c *acpConn) snapshot() acpSessionState {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.state
}

// call sends a request and waits for its response, decoding the result into out.
func (c *acpConn) call(ctx context.Context, method string, params any, out any) error {
	raw, err := c.callRaw(ctx, method, params)
	if err != nil {
		return err
	}
	if out != nil && len(raw) > 0 && string(raw) != "null" {
		if err := json.Unmarshal(raw, out); err != nil {
			return fmt.Errorf("decode %s result: %w", method, err)
		}
	}
	return nil
}

func (c *acpConn) callRaw(ctx context.Context, method string, params any) (json.RawMessage, error) {
	await, err := c.sendRequest(ctx, method, params)
	if err != nil {
		return nil, err
	}
	return await(ctx)
}

// sendRequest writes before handing back the waiter so callers can order prompts on the wire.
func (c *acpConn) sendRequest(ctx context.Context, method string, params any) (func(context.Context) (json.RawMessage, error), error) {
	id := c.nextID.Add(1)
	key := strconv.FormatInt(id, 10)
	ch := make(chan rpcMsg, 1)
	c.mu.Lock()
	c.waiters[key] = ch
	c.mu.Unlock()
	unregister := func() {
		c.mu.Lock()
		delete(c.waiters, key)
		c.mu.Unlock()
	}
	if err := c.writeContext(ctx, map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params}); err != nil {
		unregister()
		return nil, fmt.Errorf("send %s: %w", method, err)
	}
	return func(ctx context.Context) (json.RawMessage, error) {
		select {
		case m := <-ch:
			if m.Error != nil {
				return nil, m.Error
			}
			return m.Result, nil
		case <-ctx.Done():
			unregister()
			return nil, ctx.Err()
		case <-c.dead:
			unregister()
			return nil, c.exitError(method)
		}
	}, nil
}

func (c *acpConn) exitError(method string) error {
	if err, ok := c.lastErr.Load().(error); ok && err != nil {
		if method != "" {
			return fmt.Errorf("AGY ACP stream error during %s: %w", method, err)
		}
		return fmt.Errorf("AGY ACP stream error: %w", err)
	}
	msg := "AGY ACP server exited"
	if method != "" {
		msg += " during " + method
	}
	return errors.New(msg)
}

func (c *acpConn) write(v any) error {
	return c.writeContext(context.Background(), v)
}

func (c *acpConn) writeContext(ctx context.Context, v any) error {
	if os.Getenv(acpTraceEnv) != "" {
		if b, err := json.Marshal(v); err == nil {
			acpTrace(">>", b)
		}
	}
	return c.proc.WriteContext(ctx, v)
}

// acpTraceEnv names a file that receives every ACP frame (debugging aid; may contain
// prompts and tool output, so it is never enabled by default).
const acpTraceEnv = "KEPHAL_AGY_ACP_TRACE"

var acpTraceMu sync.Mutex

func acpTrace(dir string, b []byte) {
	path := os.Getenv(acpTraceEnv)
	if path == "" {
		return
	}
	acpTraceMu.Lock()
	defer acpTraceMu.Unlock()
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, "%s %s %s\n", time.Now().Format("15:04:05.000"), dir, b)
}

func (c *acpConn) notify(method string, params any) error {
	return c.write(map[string]any{"jsonrpc": "2.0", "method": method, "params": params})
}

func (c *acpConn) respond(id json.RawMessage, result any) error {
	return c.write(map[string]any{"jsonrpc": "2.0", "id": id, "result": result})
}

func (c *acpConn) respondError(id json.RawMessage, code int, msg string) error {
	return c.write(map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{"code": code, "message": msg}})
}

// attach routes notifications and agent requests to the returned inbox until detach.
func (c *acpConn) attach() (*acpInbox, func()) {
	c.mu.Lock()
	select {
	case <-c.dead:
		c.mu.Unlock()
		return nil, func() {}
	default:
	}
	prev := c.inbox
	in := newACPInbox()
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

func (c *acpConn) alive() bool {
	if c == nil {
		return false
	}
	select {
	case <-c.dead:
		return false
	default:
		return true
	}
}

func (c *acpConn) kill() {
	if c != nil && c.proc != nil {
		c.proc.Kill()
	}
}

func (c *acpConn) close() {
	if c == nil {
		return
	}
	c.closeOnce.Do(func() {
		if c.closeLife != nil {
			c.closeLife()
		}
		if c.proc != nil {
			c.proc.Close()
		}
		<-c.dead
	})
}
