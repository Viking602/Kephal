package cua

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// DriverToolSchema caches the advertised JSON Schema properties of one driver MCP tool.
type DriverToolSchema struct {
	Name                 string
	Properties           map[string]any
	Required             []string
	AdditionalProperties *bool
}

// DriverCaller abstracts the underlying per-session driver MCP client pool so the
// facade can be unit-tested cleanly with an in-memory mock driver.
type DriverCaller interface {
	EnsureSchemas(ctx context.Context, sessionKey string) (map[string]DriverToolSchema, error)
	CallDriverTool(ctx context.Context, sessionKey, sessionGoal, toolName string, args map[string]any, readOnly bool) (map[string]any, error)
	DriverSessionID(sessionKey string) string
	HasActiveSessions() bool
	CloseSession(sessionKey string)
	CloseAll()
}

// ActionOutcomeUnknownError signals that a write tool was interrupted or disconnected
// after dispatch, so callers must NOT automatically replay it.
type ActionOutcomeUnknownError struct {
	Code    string
	Message string
}

func (e *ActionOutcomeUnknownError) Error() string {
	return e.Message
}

type driverSession struct {
	sessionKey      string
	driverSessionID string
	binaryPath      string
	client          *mcp.Client
	conn            *mcp.ClientSession
	schemas         map[string]DriverToolSchema
	cursorReady     bool
	goalSet         bool
	mu              sync.Mutex
}

// DriverPool manages one long-lived `cua-driver mcp` child process per Vortex thread.
type DriverPool struct {
	mu           sync.Mutex
	sessions     map[string]*driverSession
	resolveBinFn func() string
	gen          uint64
}

// NewDriverPool constructs a DriverPool backed by the given binary resolver.
func NewDriverPool(resolveBinFn func() string) *DriverPool {
	return &DriverPool{
		sessions:     make(map[string]*driverSession),
		resolveBinFn: resolveBinFn,
	}
}

// HasActiveSessions reports whether any thread currently holds a live cua-driver MCP process.
func (p *DriverPool) HasActiveSessions() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.sessions) > 0
}

// DriverSessionID returns the active driver session identifier for sessionKey (if any).
func (p *DriverPool) DriverSessionID(sessionKey string) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if s := p.sessions[sessionKey]; s != nil {
		return s.driverSessionID
	}
	return ""
}

// EnsureSchemas returns the driver's advertised MCP tool schemas, launching the
// session's `cua-driver mcp` client if needed.
func (p *DriverPool) EnsureSchemas(ctx context.Context, sessionKey string) (map[string]DriverToolSchema, error) {
	sess, err := p.getOrStart(ctx, sessionKey, "")
	if err != nil {
		return nil, err
	}
	sess.mu.Lock()
	defer sess.mu.Unlock()
	out := make(map[string]DriverToolSchema, len(sess.schemas))
	for k, v := range sess.schemas {
		out[k] = v
	}
	return out, nil
}

// CallDriverTool invokes an underlying cua-driver MCP tool for sessionKey.
// Read-only calls automatically reconnect once on transport loss; write calls
// destroy the broken session and return ActionOutcomeUnknownError without replay.
func (p *DriverPool) CallDriverTool(ctx context.Context, sessionKey, sessionGoal, toolName string, args map[string]any, readOnly bool) (map[string]any, error) {
	sess, err := p.getOrStart(ctx, sessionKey, sessionGoal)
	if err != nil {
		return nil, err
	}

	res, callErr := p.invokeOnSession(ctx, sess, sessionGoal, toolName, args)
	if callErr == nil {
		return res, nil
	}

	if ctx.Err() != nil {
		if !readOnly {
			return nil, &ActionOutcomeUnknownError{
				Code:    "REQUEST_CANCELLED",
				Message: fmt.Sprintf("%s cancelled before driver confirmed outcome; do not replay blindly", toolName),
			}
		}
		return nil, callErr
	}

	// Check if transport died
	if isTransportDisconnectError(callErr) {
		p.evictSession(sessionKey, sess)
		if !readOnly {
			return nil, &ActionOutcomeUnknownError{
				Code:    "ACTION_OUTCOME_UNKNOWN",
				Message: fmt.Sprintf("cua-driver disconnected during write tool %s; action outcome is unknown and was NOT replayed (%v)", toolName, callErr),
			}
		}
		// Read-only reconnect + single retry
		sess2, err2 := p.getOrStart(ctx, sessionKey, sessionGoal)
		if err2 != nil {
			return nil, err2
		}
		return p.invokeOnSession(ctx, sess2, sessionGoal, toolName, args)
	}

	return nil, callErr
}

// CloseSession gracefully terminates the driver session and child process for sessionKey.
func (p *DriverPool) CloseSession(sessionKey string) {
	p.mu.Lock()
	sess := p.sessions[sessionKey]
	delete(p.sessions, sessionKey)
	p.mu.Unlock()
	if sess != nil {
		closeDriverSession(sess)
	}
}

// CloseAll tears down all active cua-driver MCP sessions (used on shutdown or disable).
func (p *DriverPool) CloseAll() {
	p.mu.Lock()
	all := make([]*driverSession, 0, len(p.sessions))
	for k, s := range p.sessions {
		all = append(all, s)
		delete(p.sessions, k)
	}
	p.mu.Unlock()
	for _, s := range all {
		closeDriverSession(s)
	}
}

func (p *DriverPool) evictSession(sessionKey string, target *driverSession) {
	p.mu.Lock()
	if p.sessions[sessionKey] == target {
		delete(p.sessions, sessionKey)
	}
	p.mu.Unlock()
	closeDriverSession(target)
}

func (p *DriverPool) getOrStart(ctx context.Context, sessionKey, sessionGoal string) (*driverSession, error) {
	bin := strings.TrimSpace(p.resolveBinFn())
	if bin == "" {
		return nil, errors.New("cua-driver is not installed; install it from Vortex Settings > Automation")
	}

	p.mu.Lock()
	if existing := p.sessions[sessionKey]; existing != nil && existing.binaryPath == bin {
		p.mu.Unlock()
		return existing, nil
	}
	old := p.sessions[sessionKey]
	delete(p.sessions, sessionKey)
	p.gen++
	gen := p.gen
	p.mu.Unlock()

	if old != nil {
		closeDriverSession(old)
	}

	driverSessID := formatDriverSessionID(sessionGoal, sessionKey, gen)
	sess, err := startDriverSession(ctx, sessionKey, driverSessID, bin)
	if err != nil {
		return nil, err
	}

	p.mu.Lock()
	// Check race: another goroutine might have started one concurrently.
	if race := p.sessions[sessionKey]; race != nil {
		p.mu.Unlock()
		closeDriverSession(sess)
		return race, nil
	}
	p.sessions[sessionKey] = sess
	p.mu.Unlock()
	return sess, nil
}

func startDriverSession(ctx context.Context, sessionKey, driverSessionID, bin string) (*driverSession, error) {
	connectCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	cmd := exec.Command(bin, "mcp")
	hideCmdWindow(cmd)
	transport := &mcp.CommandTransport{Command: cmd}
	client := mcp.NewClient(&mcp.Implementation{Name: "vortex-cua-host", Version: "0.1.0"}, nil)
	conn, err := client.Connect(connectCtx, transport, nil)
	if err != nil {
		return nil, fmt.Errorf("failed to start cua-driver mcp: %w", err)
	}

	// Fetch advertised tool schemas once on session startup.
	listRes, err := conn.ListTools(connectCtx, nil)
	if err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("failed to list cua-driver mcp tools: %w", err)
	}
	schemas := make(map[string]DriverToolSchema, len(listRes.Tools))
	for _, t := range listRes.Tools {
		schemas[t.Name] = parseDriverToolSchema(t)
	}

	return &driverSession{
		sessionKey:      sessionKey,
		driverSessionID: driverSessionID,
		binaryPath:      bin,
		client:          client,
		conn:            conn,
		schemas:         schemas,
	}, nil
}

func (p *DriverPool) invokeOnSession(ctx context.Context, sess *driverSession, sessionGoal, toolName string, args map[string]any) (map[string]any, error) {
	sess.mu.Lock()
	defer sess.mu.Unlock()

	if !sess.cursorReady {
		sess.cursorReady = true
		p.setupAgentCursorLocked(ctx, sess, sessionGoal)
	} else if sessionGoal != "" && !sess.goalSet {
		sess.goalSet = true
		p.setupAgentCursorLocked(ctx, sess, sessionGoal)
	}

	callArgs := cloneShallowMap(args)
	if sess.driverSessionID != "" {
		// Inject driver session id where supported by schema
		if sc, ok := sess.schemas[toolName]; ok {
			if toolName == "move_cursor" || toolName == "get_agent_cursor_state" {
				if _, hasProp := sc.Properties["cursor_id"]; hasProp && callArgs["cursor_id"] == nil {
					callArgs["cursor_id"] = sess.driverSessionID
				}
			}
			if _, hasProp := sc.Properties["session"]; hasProp && callArgs["session"] == nil {
				callArgs["session"] = sess.driverSessionID
			}
		}
	}

	res, err := sess.conn.CallTool(ctx, &mcp.CallToolParams{
		Name:      toolName,
		Arguments: callArgs,
	})
	if err != nil {
		return nil, err
	}
	return decodeDriverCallResult(res), nil
}

func (p *DriverPool) setupAgentCursorLocked(ctx context.Context, sess *driverSession, sessionGoal string) {
	label := "Vortex"
	if g := sanitizeGoalLabel(sessionGoal); g != "" {
		label = g
		sess.goalSet = true
	}
	cctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	if sc, ok := sess.schemas["set_agent_cursor_motion"]; ok {
		args := map[string]any{}
		if _, has := sc.Properties["cursor_id"]; has {
			args["cursor_id"] = sess.driverSessionID
		}
		if _, has := sc.Properties["session"]; has {
			args["session"] = sess.driverSessionID
		}
		if _, has := sc.Properties["cursor_label"]; has {
			args["cursor_label"] = label
		}
		if _, has := sc.Properties["label"]; has {
			args["label"] = label
		}
		if len(args) > 0 {
			_, _ = sess.conn.CallTool(cctx, &mcp.CallToolParams{Name: "set_agent_cursor_motion", Arguments: args})
		}
	}
	if sc, ok := sess.schemas["set_agent_cursor_style"]; ok {
		args := map[string]any{}
		if _, has := sc.Properties["cursor_id"]; has {
			args["cursor_id"] = sess.driverSessionID
		}
		if _, has := sc.Properties["session"]; has {
			args["session"] = sess.driverSessionID
		}
		if _, has := sc.Properties["label"]; has {
			args["label"] = label
		}
		if _, has := sc.Properties["color"]; has {
			args["color"] = "#7C5CFF"
		}
		if len(args) > 0 {
			_, _ = sess.conn.CallTool(cctx, &mcp.CallToolParams{Name: "set_agent_cursor_style", Arguments: args})
		}
	}
}

func closeDriverSession(sess *driverSession) {
	if sess == nil || sess.conn == nil {
		return
	}
	sess.mu.Lock()
	defer sess.mu.Unlock()
	if _, ok := sess.schemas["end_session"]; ok && sess.driverSessionID != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_, _ = sess.conn.CallTool(ctx, &mcp.CallToolParams{
			Name:      "end_session",
			Arguments: map[string]any{"session": sess.driverSessionID},
		})
		cancel()
	}
	_ = sess.conn.Close()
}

func parseDriverToolSchema(t *mcp.Tool) DriverToolSchema {
	out := DriverToolSchema{
		Name:       t.Name,
		Properties: map[string]any{},
	}
	if t.InputSchema == nil {
		return out
	}
	raw, err := json.Marshal(t.InputSchema)
	if err != nil {
		return out
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return out
	}
	if props, ok := obj["properties"].(map[string]any); ok {
		out.Properties = props
	}
	if reqs, ok := obj["required"].([]any); ok {
		for _, r := range reqs {
			if s, ok := r.(string); ok {
				out.Required = append(out.Required, s)
			}
		}
	}
	if ap, ok := obj["additionalProperties"].(bool); ok {
		out.AdditionalProperties = &ap
	}
	return out
}

func decodeDriverCallResult(res *mcp.CallToolResult) map[string]any {
	if res == nil {
		return map[string]any{"ok": false, "message": "empty driver response"}
	}
	if res.StructuredContent != nil {
		if raw, err := json.Marshal(res.StructuredContent); err == nil {
			var obj map[string]any
			if err := json.Unmarshal(raw, &obj); err == nil && obj != nil {
				if res.IsError {
					obj["isError"] = true
					if _, hasOK := obj["ok"]; !hasOK {
						obj["ok"] = false
					}
				}
				return obj
			}
		}
	}
	var texts []string
	for _, c := range res.Content {
		if tc, ok := c.(*mcp.TextContent); ok && tc != nil && strings.TrimSpace(tc.Text) != "" {
			texts = append(texts, tc.Text)
		}
	}
	joined := strings.TrimSpace(strings.Join(texts, "\n"))
	if joined != "" {
		var obj map[string]any
		if err := json.Unmarshal([]byte(joined), &obj); err == nil && obj != nil {
			if res.IsError {
				obj["isError"] = true
				if _, hasOK := obj["ok"]; !hasOK {
					obj["ok"] = false
				}
			}
			return obj
		}
		if res.IsError {
			return map[string]any{"ok": false, "isError": true, "message": joined}
		}
		return map[string]any{"ok": true, "text": joined}
	}
	if res.IsError {
		return map[string]any{"ok": false, "isError": true, "message": "driver tool returned an error"}
	}
	return map[string]any{"ok": true}
}

func isTransportDisconnectError(err error) bool {
	if err == nil {
		return false
	}
	low := strings.ToLower(err.Error())
	return strings.Contains(low, "eof") ||
		strings.Contains(low, "broken pipe") ||
		strings.Contains(low, "connection closed") ||
		strings.Contains(low, "closed pipe") ||
		strings.Contains(low, "process already finished")
}

var goalSlugRe = regexp.MustCompile(`[^a-zA-Z0-9 -]+`)

func sanitizeGoalLabel(goal string) string {
	g := strings.TrimSpace(goalSlugRe.ReplaceAllString(goal, " "))
	g = strings.Join(strings.Fields(g), " ")
	if len(g) > 48 {
		g = strings.TrimSpace(g[:48])
	}
	return g
}

func formatDriverSessionID(goal, sessionKey string, gen uint64) string {
	prefix := "vortex"
	if g := sanitizeGoalLabel(goal); g != "" {
		slug := strings.ToLower(strings.ReplaceAll(g, " ", "-"))
		if len(slug) > 24 {
			slug = strings.TrimRight(slug[:24], "-")
		}
		if slug != "" {
			prefix = slug
		}
	} else if sessionKey != "" {
		clean := strings.TrimSpace(sessionKey)
		if len(clean) > 16 {
			clean = clean[:16]
		}
		prefix = "vortex-" + clean
	}
	return fmt.Sprintf("%s-cua-%s-%d", prefix, randomShortHex(3), gen)
}
