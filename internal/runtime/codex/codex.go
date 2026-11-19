package codex

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
	"akivli/internal/runtime/stdio"
)

type Adapter struct{ Executable string }

func (a Adapter) commandName(cfg domain.RuntimeConfig) string {
	if exe := strings.TrimSpace(cfg.Executable); exe != "" {
		return exe
	}
	if exe := strings.TrimSpace(a.Executable); exe != "" {
		return exe
	}
	return "codex"
}

func (a Adapter) resolve(cfg domain.RuntimeConfig) (platform.ResolvedExecutable, error) {
	return platform.ResolveExecutable(a.commandName(cfg))
}

// BuildArgs returns the structured CLI arguments and JSON-RPC thread params
// for launching Codex app-server under the given thread and runtime config.
func BuildArgs(t domain.Thread, cfg domain.RuntimeConfig, tool *agent.ToolAccess) ([]string, map[string]any, error) {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	effort := domain.EffectiveEffort(t.Effort, cfg.Effort)
	tier := domain.EffectiveServiceTier(t.ServiceTier, cfg.ServiceTier)
	args := []string{"app-server", "--listen", "stdio://"}
	if mode == domain.ModeBypass {
		args = append(args, "-c", "approval_policy=never", "-c", "sandbox_mode=danger-full-access")
	}
	if effort != "" {
		args = append(args, "-c", "model_reasoning_effort="+string(effort))
	}
	switch tier {
	case domain.TierFast:
		args = append(args, "-c", "features.fast_mode=true", "-c", "service_tier=fast")
	case domain.TierUltrafast:
		args = append(args, "-c", "features.ultrafast_mode=true", "-c", "service_tier=ultrafast")
	}
	if tool != nil {
		values := []string{"mcp", "--data-dir", tool.DataDir}
		quoted := make([]string, 0, len(values))
		for _, value := range values {
			quoted = append(quoted, strconv.Quote(value))
		}
		args = append(args,
			"-c", "mcp_servers.akivli.command="+strconv.Quote(tool.Executable),
			"-c", "mcp_servers.akivli.args=["+strings.Join(quoted, ",")+"]",
			"-c", "mcp_servers.akivli.env_vars=["+strconv.Quote(agent.ToolTokenEnv)+"]")
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, nil, err
	}
	args = append(args, extra...)

	params := map[string]any{}
	if t.Worktree != "" {
		params["cwd"] = t.Worktree
	}
	switch mode {
	case domain.ModeBypass:
		params["approvalPolicy"] = "never"
		params["sandbox"] = "danger-full-access"
	case domain.ModeAuto:
		params["approvalPolicy"] = "on-request"
		params["approvalsReviewer"] = "auto_review"
		params["sandbox"] = "workspace-write"
	default:
		params["approvalPolicy"] = "on-request"
		params["approvalsReviewer"] = "user"
		params["sandbox"] = "workspace-write"
	}
	if t.ProviderID != "" {
		params["threadId"] = t.ProviderID
		params["excludeTurns"] = true
	}
	model := strings.TrimSpace(t.Model)
	if model == "" {
		model = strings.TrimSpace(cfg.Model)
	}
	if model != "" {
		params["model"] = model
	}
	if tier == domain.TierFast || tier == domain.TierUltrafast {
		params["serviceTier"] = string(tier)
	}
	return args, params, nil
}

// Preview builds a deterministic launch preview without starting Codex.
func (a Adapter) Preview(t domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	effort := domain.EffectiveEffort(t.Effort, cfg.Effort)
	cmdName := a.commandName(cfg)
	preview := agent.LaunchPreview{
		Executable: cmdName,
		Mode:       mode,
		EnvKeys:    agent.EnvKeys(cfg.Env),
	}
	args, rpcParams, err := BuildArgs(t, cfg, nil)
	if err != nil {
		preview.Error = err.Error()
		preview.CommandLine = agent.FormatCommand(cmdName, []string{"app-server", "--listen", "stdio://"})
		return preview
	}
	if effort != "" {
		rpcParams["effort"] = string(effort)
	}
	preview.Args = args
	preview.RPCParams = rpcParams
	if resolved, rerr := a.resolve(cfg); rerr == nil {
		preview.ResolvedPath = resolved.DisplayPath
	}
	preview.CommandLine = agent.FormatCommand(cmdName, args)
	return preview
}

func (a Adapter) Probe(parent context.Context) agent.Info {
	return a.ProbeWith(parent, domain.RuntimeConfig{})
}

func (a Adapter) ProbeWith(parent context.Context, cfg domain.RuntimeConfig) agent.Info {
	ctx, cancel := context.WithTimeout(parent, 12*time.Second)
	defer cancel()
	preview := a.Preview(domain.Thread{Runtime: "codex"}, cfg)
	info := agent.Info{
		Name: "Codex",
		Capabilities: map[string]agent.Capability{
			"approval": {State: "supported"}, "bypass": {State: "supported"},
			"resume": {State: "supported"}, "interrupt": {State: "supported"},
			"stream": {State: "supported"}, "queue": {State: "host_managed"},
			"steer": {State: "supported"},
		},
		Launch: &preview,
	}
	resolved, err := a.resolve(cfg)
	if err != nil {
		info.Diagnostic = "Codex CLI executable was not found: " + agent.SafeText(err.Error(), 240)
		return info
	}
	info.Path = resolved.DisplayPath
	preview.ResolvedPath = resolved.DisplayPath
	info.Version, err = platform.VersionWith(ctx, resolved.Path, resolved.PrefixArgs)
	if err != nil {
		info.Diagnostic = "Could not read the Codex CLI version."
		return info
	}
	probeArgs := append(append([]string(nil), resolved.PrefixArgs...), "app-server", "--listen", "stdio://")
	env := agent.BuildEnv(os.Environ(), []string{"CODEX_THREAD_ID", agent.ToolTokenEnv}, cfg.Env)
	p, err := stdio.Open(ctx, resolved.Path, "", probeArgs, env)
	if err != nil {
		info.Diagnostic = agent.SafeText(err.Error(), 400)
		return info
	}
	defer p.Close()
	rpc := connect(ctx, p)
	if err := initialize(ctx, rpc); err != nil {
		info.Diagnostic = "Codex app-server did not complete its stdio handshake: " + agent.SafeText(err.Error(), 400)
		return info
	}
	var account struct {
		Account            json.RawMessage `json:"account"`
		RequiresOpenaiAuth bool            `json:"requiresOpenaiAuth"`
	}
	if err := rpc.call(ctx, "account/read", map[string]bool{"refreshToken": false}, &account); err != nil {
		info.Diagnostic = "The app-server handshake passed. Authentication could not be determined."
	} else if account.RequiresOpenaiAuth && (len(account.Account) == 0 || string(account.Account) == "null") {
		info.Diagnostic = "The app-server handshake passed. Sign in with the official Codex CLI if required."
	} else {
		info.Diagnostic = "The app-server handshake passed."
	}
	info.Available = true
	return info
}

func open(ctx context.Context, resolved platform.ResolvedExecutable, cwd string, args []string, cfg domain.RuntimeConfig, tool *agent.ToolAccess) (*stdio.Process, error) {
	fullArgs := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	fullArgs = append(fullArgs, resolved.PrefixArgs...)
	fullArgs = append(fullArgs, args...)
	env := agent.BuildEnv(os.Environ(), []string{"CODEX_THREAD_ID", agent.ToolTokenEnv}, cfg.Env)
	if tool != nil {
		env = append(env, agent.ToolTokenEnv+"="+tool.Token)
	}
	return stdio.Open(ctx, resolved.Path, cwd, fullArgs, env)
}

func initialize(ctx context.Context, r *rpc) error {
	err := r.call(ctx, "initialize", map[string]any{"clientInfo": map[string]string{
		"name": "akivli", "title": "akivli", "version": "0.1.0",
	}}, nil)
	if err != nil {
		return err
	}
	return r.notify("initialized")
}

type turn struct {
	ID, Status string
	Error      *struct{ Message string }
}

func (a Adapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	resolved, err := a.resolve(spec.Config)
	if err != nil {
		return fail(err)
	}
	args, params, err := BuildArgs(spec.Thread, spec.Config, spec.Tools)
	if err != nil {
		return fail(err)
	}
	life, closeLife := context.WithCancel(ctx)
	p, err := open(life, resolved, spec.Thread.Worktree, args, spec.Config, spec.Tools)
	if err != nil {
		closeLife()
		return fail(err)
	}
	defer closeLife()
	defer p.Close()
	r := connect(life, p)

	boot, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	if err := initialize(boot, r); err != nil {
		return fail(err)
	}
	method := "thread/start"
	if spec.Thread.ProviderID != "" {
		method = "thread/resume"
	}
	var thread struct {
		Thread struct{ ID string }
		Model  string
	}
	if err := r.call(boot, method, params, &thread); err != nil {
		return fail(err)
	}
	if thread.Thread.ID == "" || (spec.Thread.ProviderID != "" && spec.Thread.ProviderID != thread.Thread.ID) {
		return fail(errors.New("Codex did not return the expected session ID"))
	}
	if err := sink.Bound(thread.Thread.ID, thread.Model); err != nil {
		return fail(err)
	}
	select {
	case control := <-controls:
		if control.Kind == "cancel" {
			return agent.Result(domain.Cancelled, "Cancelled before the user message reached Codex.")
		}
	default:
	}

	turnParams := map[string]any{
		"threadId": thread.Thread.ID, "clientUserMessageId": spec.Run.ID,
		"input": []map[string]any{{"type": "text", "text": spec.Run.Input}},
	}
	if model, ok := params["model"].(string); ok && model != "" {
		turnParams["model"] = model
	}
	if effort := domain.EffectiveEffort(spec.Thread.Effort, spec.Config.Effort); effort != "" {
		turnParams["effort"] = string(effort)
	}
	tier := domain.EffectiveServiceTier(spec.Thread.ServiceTier, spec.Config.ServiceTier)
	if tier == domain.TierFast || tier == domain.TierUltrafast {
		turnParams["serviceTier"] = string(tier)
	} else if spec.Thread.ProviderID != "" {
		// Explicitly reset resumed thread turns to standard speed per Codex app-server TurnStartParams.
		turnParams["serviceTierForTurn"] = "default"
	}
	turnStartedAt := time.Now()
	var started struct{ Turn turn }
	if err := r.call(boot, "turn/start", turnParams, &started); err != nil {
		var rejected *rpcError
		if errors.As(err, &rejected) {
			return fail(err)
		}
		return unknown(fmt.Errorf("turn/start confirmation was lost: %w", err))
	}
	if started.Turn.ID == "" {
		return unknown(errors.New("Codex accepted the request without a turn ID"))
	}
	if err := sink.Started(started.Turn.ID); err != nil {
		return unknown(err)
	}
	return (&run{
		rpc: r, thread: thread.Thread.ID, turn: started.Turn.ID, sink: sink,
		pending:     make(map[string]pendingApproval),
		startedAt:   turnStartedAt,
		serviceTier: string(tier),
	}).stream(ctx, controls)
}

func fail(err error) agent.Outcome    { return agent.Result(domain.Failed, err.Error()) }
func unknown(err error) agent.Outcome { return agent.Result(domain.NeedsReconcile, err.Error()) }

type pendingApproval struct {
	wireID    json.RawMessage
	expires   time.Time
	canAccept bool
}

type run struct {
	*rpc
	thread, turn  string
	sink          agent.Sink
	pending       map[string]pendingApproval
	cancelling    bool
	startedAt     time.Time
	firstDeltaAt  time.Time
	lastSpeedEmit time.Time
	asciiChars    float64
	nonASCIIRunes float64
	exactUsage    bool
	lastMetrics   domain.UsageMetrics
	serviceTier   string
}

func (r *run) stream(ctx context.Context, controls <-chan agent.Control) agent.Outcome {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	var stopAfter <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			return unknown(ctx.Err())
		case <-stopAfter:
			return unknown(errors.New("Codex did not confirm interruption before the timeout"))
		case control := <-controls:
			switch control.Kind {
			case "steer":
				u := agent.Update{ID: control.ID, Kind: "steer", Status: "acknowledged"}
				if r.cancelling {
					u.Status = "declined"
				} else {
					callCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
					err := r.call(callCtx, "turn/steer", map[string]any{
						"threadId": r.thread, "expectedTurnId": r.turn, "clientUserMessageId": control.ID,
						"input": []map[string]string{{"type": "text", "text": control.Text}},
					}, nil)
					cancel()
					if err != nil {
						var rejected *rpcError
						if !errors.As(err, &rejected) {
							return unknown(fmt.Errorf("steer confirmation was lost: %w", err))
						}
						u.Status = "declined"
					}
				}
				if err := r.sink.Update(u); err != nil {
					return unknown(err)
				}
			case "cancel":
				if r.cancelling {
					continue
				}
				r.cancelling = true
				callCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
				err := r.call(callCtx, "turn/interrupt", map[string]string{"threadId": r.thread, "turnId": r.turn}, nil)
				cancel()
				if err != nil {
					_ = r.sink.Update(agent.Update{ID: "interrupt", Kind: "diagnostic", Title: "Interrupt", Text: err.Error()})
				}
				stopAfter = time.After(8 * time.Second)
			case "approval":
				p, ok := r.pending[control.ID]
				if !ok || r.cancelling || !time.Now().Before(p.expires) {
					continue
				}
				if control.Decision == "accept" && !p.canAccept {
					control.Decision = "decline"
				}
				if err := r.answer(p.wireID, control.Decision); err != nil {
					return unknown(err)
				}
				// Keep the wire identity until the provider explicitly resolves
				// the request or the run becomes terminal.
				p.expires = time.Time{}
				r.pending[control.ID] = p
			}
		case now := <-ticker.C:
			for id, approval := range r.pending {
				if !approval.expires.IsZero() && !now.Before(approval.expires) {
					if err := r.answer(approval.wireID, "decline"); err != nil {
						return unknown(err)
					}
					if err := r.sink.ApprovalResolved(id, "expired"); err != nil {
						return unknown(err)
					}
					delete(r.pending, id)
				}
			}
		case msg, ok := <-r.inbox:
			if !ok {
				<-r.done
				return unknown(r.readErr)
			}
			outcome, err := r.handle(msg)
			if err != nil {
				return unknown(err)
			}
			if outcome != nil {
				return *outcome
			}
		}
	}
}
