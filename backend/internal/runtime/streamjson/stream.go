package streamjson

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/stdio"
)

type Decoder interface {
	Decode(json.RawMessage) (Event, error)
}

type Codec interface {
	Name() string
	Args(domain.Thread) []string
	Input(string) any
	Decode(json.RawMessage) (Event, error)
}

// StatefulCodec is optionally implemented by codecs that track per-run streaming
// state (such as Anthropic content_block_start / input_json_delta buffers).
type StatefulCodec interface {
	Codec
	NewDecoder() Decoder
}

// RichInputCodec is optionally implemented by stream-json codecs that
// accept attached images/files alongside the user prompt text.
type RichInputCodec interface {
	Codec
	InputWithAttachments(text string, attachments []domain.Attachment) any
}

// ConfigurableCodec is optionally implemented by stream-json codecs that
// accept per-runtime launch settings (mode, default model, extra args).
type ConfigurableCodec interface {
	Codec
	ArgsFor(domain.Thread, domain.RuntimeConfig) ([]string, error)
}

// CustomModelCodec is optionally implemented by stream-json codecs that resolve
// user-configured custom model providers into bare CLI model flags, per-run
// environment overrides, stripped auth vars, and qualified Kephal bound IDs.
type CustomModelCodec interface {
	ResolveCustomModelExecution(t domain.Thread, cfg domain.RuntimeConfig, providers []domain.CustomModelProvider) (effectiveThread domain.Thread, extraEnv []domain.EnvVar, stripEnv []string, boundModel string)
}

// CustomModelProxyCodec is optionally implemented by stream-json codecs that can
// route OAuth-authenticated custom model providers through Kephal's local proxy.
type CustomModelProxyCodec interface {
	ResolveCustomModelExecutionWithProxy(t domain.Thread, cfg domain.RuntimeConfig, providers []domain.CustomModelProvider, proxyBaseURL, proxyToken string) (effectiveThread domain.Thread, extraEnv []domain.EnvVar, stripEnv []string, boundModel string)
}

// ModelProber is optionally implemented by stream-json codecs that can query
// the local CLI for its real live model catalog.
type ModelProber interface {
	ProbeModels(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) []domain.ModelInfo
}

// CatalogProber is optionally implemented by stream-json codecs that can query
// both live models and live slash commands / skills in a single probe round-trip.
type CatalogProber interface {
	ProbeCatalog(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) ([]domain.ModelInfo, []domain.AgentCommand)
}

// CommandProber is optionally implemented by stream-json codecs that discover
// agent-specific slash commands and skills.
type CommandProber interface {
	ProbeCommands(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) []domain.AgentCommand
}

// StatusProber is optionally implemented by stream-json codecs that can query
// the local CLI for logged-in account details and real-time quota buckets.
type StatusProber interface {
	ProbeStatus(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo)
}

type SubagentStep struct {
	ParentID string `json:"-"`
	Tool     string `json:"tool"`
	Target   string `json:"target,omitempty"`
	Status   string `json:"status,omitempty"`
}

// ControlRequest represents an inbound host interaction request emitted by a
// stream-json runtime (such as Claude Code's `control_request` / `can_use_tool`
// for AskUserQuestion or tool permissions).
type ControlRequest struct {
	RequestID   string
	Subtype     string
	ToolName    string
	ItemID      string
	Method      string
	Summary     string
	Input       json.RawMessage
	AutoDecline bool
	Cancelled   bool
}

// ControlResponder is optionally implemented by codecs that handle inbound
// stream-json control_request frames by formatting the corresponding stdin
// control_response payload for a user decision.
type ControlResponder interface {
	BuildControlResponse(req ControlRequest, decision string) any
}

type Event struct {
	SessionID, Model string
	Updates          []agent.Update
	ChildSteps       []SubagentStep
	ControlRequests  []ControlRequest
	DeltaText        string
	Usage            *domain.UsageMetrics
	Quota            *agent.QuotaInfo
	Result           *agent.Outcome
	Denied           bool
}

type Adapter struct {
	Codec
	Command, Executable, Restriction string
	Pool                             *SessionPool
}

func (a Adapter) EvictThread(threadID string) {
	if a.Pool != nil {
		a.Pool.EvictThread(threadID)
	}
}

func (a Adapter) Close() error {
	if a.Pool != nil {
		a.Pool.Close()
	}
	return nil
}

func (a Adapter) commandName(cfg domain.RuntimeConfig) string {
	if exe := strings.TrimSpace(cfg.Executable); exe != "" {
		return exe
	}
	if exe := strings.TrimSpace(a.Executable); exe != "" {
		return exe
	}
	return a.Command
}

func (a Adapter) resolve(cfg domain.RuntimeConfig) (platform.ResolvedExecutable, error) {
	return platform.ResolveExecutable(a.commandName(cfg))
}

func (a Adapter) buildArgs(t domain.Thread, cfg domain.RuntimeConfig) ([]string, error) {
	if cc, ok := a.Codec.(ConfigurableCodec); ok {
		return cc.ArgsFor(t, cfg)
	}
	args := append([]string(nil), a.Args(t)...)
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, err
	}
	return append(args, extra...), nil
}

// Preview builds a deterministic launch preview for the adapter without executing the CLI.
func (a Adapter) Preview(t domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	cmdName := a.commandName(cfg)
	preview := agent.LaunchPreview{
		Executable: cmdName,
		Mode:       mode,
		EnvKeys:    agent.EnvKeys(cfg.Env),
	}
	args, err := a.buildArgs(t, cfg)
	if err != nil {
		preview.Error = err.Error()
		preview.CommandLine = agent.FormatCommand(cmdName, a.Args(t))
		return preview
	}
	preview.Args = args
	if resolved, rerr := a.resolve(cfg); rerr == nil {
		preview.ResolvedPath = resolved.DisplayPath
	}
	preview.CommandLine = agent.FormatCommand(cmdName, args)
	return preview
}

func (a Adapter) Probe(parent context.Context) agent.Info {
	return a.ProbeWith(parent, domain.RuntimeConfig{})
}

// ProbeQuota runs only the codec's StatusProber (without re-running --version,
// latest-version lookup, or model/command discovery) for fast quota refreshes.
func (a Adapter) ProbeQuota(parent context.Context, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	sp, ok := a.Codec.(StatusProber)
	if !ok {
		return nil, nil
	}
	ctx, cancel := context.WithTimeout(parent, 25*time.Second)
	defer cancel()
	resolved, err := a.resolve(cfg)
	if err != nil {
		return nil, nil
	}
	return sp.ProbeStatus(ctx, resolved, cfg)
}

func (a Adapter) ProbeWith(parent context.Context, cfg domain.RuntimeConfig) agent.Info {
	ctx, cancel := context.WithTimeout(parent, 25*time.Second)
	defer cancel()
	preview := a.Preview(domain.Thread{Runtime: a.Command}, cfg)
	info := agent.Info{
		Name: a.Name(),
		Capabilities: map[string]agent.Capability{
			"approval":  {State: "unsupported", Reason: a.Restriction},
			"bypass":    {State: "supported"},
			"resume":    {State: "supported"},
			"stream":    {State: "supported"},
			"interrupt": {State: "host_managed", Reason: "Stops the managed process and waits for exit."},
			"steer":     {State: "unsupported"},
			"queue":     {State: "host_managed"},
		},
		Launch: &preview,
	}
	resolved, err := a.resolve(cfg)
	if err != nil {
		info.Diagnostic = fmt.Sprintf("%s CLI executable was not found: %s", a.Name(), agent.SafeText(err.Error(), 240))
		return info
	}
	info.Path = resolved.DisplayPath
	preview.ResolvedPath = resolved.DisplayPath

	// Run --version, live model/command discovery, account/quota probe, and latest-version check concurrently.
	var (
		ver       string
		verErr    error
		latestVer string
		models    []domain.ModelInfo
		commands  []domain.AgentCommand
		account   *agent.AccountInfo
		quota     *agent.QuotaInfo
		wg        sync.WaitGroup
	)
	wg.Go(func() {
		ver, verErr = platform.VersionWithEnv(ctx, resolved.Path, resolved.PrefixArgs, childEnv(cfg.Env))
	})
	wg.Go(func() {
		latestVer, _ = agent.CheckLatestVersion(ctx, a.Command, "")
	})
	if cp, ok := a.Codec.(CatalogProber); ok {
		wg.Go(func() {
			models, commands = cp.ProbeCatalog(ctx, resolved, cfg)
		})
	} else {
		if mp, ok := a.Codec.(ModelProber); ok {
			wg.Go(func() {
				models = mp.ProbeModels(ctx, resolved, cfg)
			})
		}
		if cp, ok := a.Codec.(CommandProber); ok {
			wg.Go(func() {
				commands = cp.ProbeCommands(ctx, resolved, cfg)
			})
		}
	}
	if sp, ok := a.Codec.(StatusProber); ok {
		wg.Go(func() {
			account, quota = sp.ProbeStatus(ctx, resolved, cfg)
		})
	}
	wg.Wait()
	if verErr != nil {
		info.Diagnostic = "CLI was found, but its version could not be read."
		return info
	}
	info.Version = ver
	info.LatestVersion = latestVer
	info.UpdateAvailable = agent.IsNewerVersion(ver, latestVer)
	info.Account = account
	info.Quota = quota
	info.Available = true
	info.Diagnostic = "CLI detected. " + a.Restriction
	// Do not surface static/built-in login models when the CLI's own status probe
	// confirms the account is not signed in (e.g. unauthenticated Claude Code or AGY).
	if _, hasStatus := a.Codec.(StatusProber); hasStatus {
		if account == nil || !account.LoggedIn {
			models = nil
		}
	}
	info.Models = models
	info.Commands = commands
	return info
}

// mergeProfileArgs appends materialized isolation flags without duplicating
// inline flags already set by a base codec (e.g. Claude's plan/title/reviewer
// modes or AGY's --include-default-customizations=false).
// normalizeStreamProfileArgs adapts ACP-style profile args for top-level stream-json CLI
// invocations (e.g. top-level `agy` expects `--gemini_dir` and rejects ACP-only
// `--gemini-dir` / `--include-default-customizations`).
func normalizeStreamProfileArgs(command string, profileArgs []string) []string {
	if !strings.EqualFold(strings.TrimSpace(command), "agy") || len(profileArgs) == 0 {
		return profileArgs
	}
	out := make([]string, 0, len(profileArgs))
	for _, a := range profileArgs {
		if strings.HasPrefix(a, "--include-default-customizations") {
			continue
		}
		if a == "--gemini-dir" {
			out = append(out, "--gemini_dir")
			continue
		}
		if strings.HasPrefix(a, "--gemini-dir=") {
			out = append(out, "--gemini_dir="+strings.TrimPrefix(a, "--gemini-dir="))
			continue
		}
		out = append(out, a)
	}
	return out
}

func mergeProfileArgs(base, profileArgs []string) []string {
	if len(profileArgs) == 0 {
		return base
	}
	hasStrict := false
	hasMCP := false
	hasSettingSources := false
	hasSettings := false
	hasNoPersist := false
	for _, a := range profileArgs {
		switch a {
		case "--strict-mcp-config":
			hasStrict = true
		case "--mcp-config":
			hasMCP = true
		case "--setting-sources":
			hasSettingSources = true
		case "--settings":
			hasSettings = true
		case "--no-session-persistence":
			hasNoPersist = true
		}
	}
	out := make([]string, 0, len(base)+len(profileArgs))
	for i := 0; i < len(base); i++ {
		switch base[i] {
		case "--strict-mcp-config":
			if hasStrict {
				continue
			}
		case "--mcp-config":
			if hasMCP {
				i++
				continue
			}
		case "--setting-sources":
			if hasSettingSources {
				i++
				continue
			}
		case "--settings":
			if hasSettings {
				i++
				continue
			}
		case "--no-session-persistence":
			if hasNoPersist {
				continue
			}
		}
		out = append(out, base[i])
	}
	return append(out, profileArgs...)
}

func (a Adapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	resolved, err := a.resolve(spec.Config)
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	effectiveThread := spec.Thread
	var customEnv []domain.EnvVar
	var customStrip []string
	var customBoundModel string
	if cmpc, ok := a.Codec.(CustomModelProxyCodec); ok {
		effectiveThread, customEnv, customStrip, customBoundModel = cmpc.ResolveCustomModelExecutionWithProxy(spec.Thread, spec.Config, spec.ModelProviders, spec.ProxyBaseURL, spec.ProxyToken)
	} else if cmc, ok := a.Codec.(CustomModelCodec); ok {
		effectiveThread, customEnv, customStrip, customBoundModel = cmc.ResolveCustomModelExecution(spec.Thread, spec.Config, spec.ModelProviders)
	}
	args, err := a.buildArgs(effectiveThread, spec.Config)
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	applyProfile := spec.Profile != nil && (len(spec.Profile.ExtraArgs) > 0 || len(spec.Profile.Env) > 0)
	var normProfileArgs []string
	if applyProfile {
		normProfileArgs = normalizeStreamProfileArgs(a.Command, spec.Profile.ExtraArgs)
		args = mergeProfileArgs(args, normProfileArgs)
	}
	fullArgs := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	fullArgs = append(fullArgs, resolved.PrefixArgs...)
	fullArgs = append(fullArgs, args...)
	envOverrides := append([]domain.EnvVar(nil), spec.Config.Env...)
	if applyProfile && len(spec.Profile.Env) > 0 {
		envOverrides = append(envOverrides, spec.Profile.Env...)
	}
	if len(customEnv) > 0 {
		envOverrides = append(envOverrides, customEnv...)
	}
	if spec.Tools != nil {
		if spec.Tools.Token != "" {
			envOverrides = append(envOverrides, domain.EnvVar{Key: agent.ToolTokenEnv, Value: spec.Tools.Token})
		}
		if spec.Tools.ThreadID != "" {
			envOverrides = append(envOverrides, domain.EnvVar{Key: agent.ThreadIDEnv, Value: spec.Tools.ThreadID})
		}
		if spec.Tools.DataDir != "" {
			envOverrides = append(envOverrides, domain.EnvVar{Key: "KEPHAL_DATA_DIR", Value: spec.Tools.DataDir})
		}
	}
	env := childEnvWithStrip(customStrip, envOverrides)

	usePool := a.Pool != nil && spec.Thread.ID != "" && spec.Thread.Role != "reviewer"
	var launchSig string
	if usePool {
		tNoResume := effectiveThread
		tNoResume.ProviderID = ""
		argsNoResume, err := a.buildArgs(tNoResume, spec.Config)
		if err != nil {
			return agent.Result(domain.Failed, err.Error())
		}
		if applyProfile {
			argsNoResume = mergeProfileArgs(argsNoResume, normProfileArgs)
		}
		launchSig = streamLaunchSig(resolved, spec.Thread.Worktree, argsNoResume, env)
		if applyProfile && spec.Profile.Hash != "" {
			launchSig = domain.Digest([]byte(launchSig + "\x00" + spec.Profile.Hash))
		}
	}

	inputText := agent.FormatSkillsForStreamPrompt(a.Command, spec.Run.Input, spec.Run.Skills)
	var inputPayload any
	if rc, ok := a.Codec.(RichInputCodec); ok && len(spec.Run.Attachments) > 0 {
		inputPayload = rc.InputWithAttachments(inputText, spec.Run.Attachments)
	} else {
		inputPayload = a.Input(inputText)
	}

	for attempt := 0; attempt < 2; attempt++ {
		outcome, retry := a.executeAttempt(ctx, spec, sink, controls, resolved, fullArgs, env, inputPayload, usePool, launchSig, attempt == 0, customBoundModel)
		if !retry {
			return outcome
		}
	}
	return agent.Result(domain.Failed, "Provider exited without a result.")
}

func (a Adapter) executeAttempt(
	ctx context.Context,
	spec agent.Spec,
	sink agent.Sink,
	controls <-chan agent.Control,
	resolved platform.ResolvedExecutable,
	fullArgs []string,
	env []string,
	inputPayload any,
	usePool bool,
	launchSig string,
	allowReuse bool,
	customBoundModel string,
) (agent.Outcome, bool) {
	var (
		sess    *warmSession
		proc    *stdio.Process
		reused  bool
		keep    bool
		packets <-chan stdio.Packet
		detach  = func() {}
	)
	if usePool {
		if allowReuse {
			if warm := a.Pool.acquire(spec.Thread.ID, launchSig, spec.Thread.ProviderID); warm != nil {
				sess = warm
				proc = warm.proc
				reused = true
			}
		}
		if sess == nil {
			life, closeLife := context.WithCancel(context.Background())
			p, err := stdio.OpenSandboxed(life, spec.Sandbox, resolved.Path, spec.Thread.Worktree, fullArgs, env)
			if err != nil {
				closeLife()
				return agent.Result(domain.Failed, err.Error()), false
			}
			var preAttached <-chan stdio.Packet
			sess, preAttached, detach = newWarmSession(spec.Thread.ID, launchSig, p, life, closeLife)
			packets = preAttached
			a.Pool.register(sess)
			proc = p
		}
	} else {
		p, err := stdio.OpenSandboxed(ctx, spec.Sandbox, resolved.Path, spec.Thread.Worktree, fullArgs, env)
		if err != nil {
			return agent.Result(domain.Failed, err.Error()), false
		}
		proc = p
	}
	defer func() {
		detach()
		if usePool {
			a.Pool.release(sess, keep)
		} else if proc != nil {
			proc.Close()
		}
	}()

	select {
	case <-ctx.Done():
		proc.Kill()
		_ = proc.Wait()
		return agent.Result(domain.Interrupted, "Stopped when the application closed."), false
	case c := <-controls:
		if c.Kind == "cancel" {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
		}
		if c.Kind == "steer" && c.ID != "" {
			_ = sink.Update(agent.Update{ID: c.ID, Kind: "steer", Status: "declined"})
		}
	default:
	}

	if usePool {
		if packets == nil {
			var ch <-chan stdio.Packet
			ch, detach = sess.beginTurn()
			if ch == nil {
				if reused && allowReuse && ctx.Err() == nil {
					return agent.Outcome{}, true
				}
				return agent.Result(domain.Failed, "Provider exited before accepting input."), false
			}
			packets = ch
		}
	} else {
		packets = proc.Packets
	}

	if err := proc.WriteContext(ctx, inputPayload); err != nil {
		if ctx.Err() != nil {
			return agent.Result(domain.Interrupted, "Stopped when the application closed."), false
		}
		if reused && allowReuse {
			return agent.Outcome{}, true
		}
		return agent.Result(domain.Failed, "The provider input could not be confirmed."), false
	}

	bootTimer := time.NewTimer(45 * time.Second)
	defer bootTimer.Stop()
	awaitInit := bootTimer.C
	bound := spec.Thread.ProviderID
	received := false
	sawAnyPacket := false
	denied := false
	phase := 0
	sawTextInPhase := false
	lastAssistantID := ""
	sawToolAfterAssistant := false
	seenTools := make(map[string]struct{}, 8)
	toolInputs := make(map[string]string, 8)
	subagentSteps := make(map[string][]SubagentStep, 4)
	type pendingControl struct {
		req     ControlRequest
		expires time.Time
	}
	pendingControls := make(map[string]pendingControl, 4)
	buildControlReply := func(req ControlRequest, decision string) any {
		if cr, ok := a.Codec.(ControlResponder); ok {
			return cr.BuildControlResponse(req, decision)
		}
		behavior := "deny"
		if decision == "accept" || decision == "acceptForSession" {
			behavior = "allow"
		}
		return map[string]any{
			"type": "control_response",
			"response": map[string]any{
				"subtype":    "success",
				"request_id": req.RequestID,
				"response":   map[string]any{"behavior": behavior},
			},
		}
	}
	replyControl := func(req ControlRequest, decision string) error {
		return proc.WriteContext(ctx, buildControlReply(req, decision))
	}
	expireControls := func(now time.Time) error {
		for id, pc := range pendingControls {
			if pc.expires.IsZero() || now.Before(pc.expires) {
				continue
			}
			if err := replyControl(pc.req, "decline"); err != nil {
				return err
			}
			_ = sink.ApprovalResolved(id, "expired")
			delete(pendingControls, id)
		}
		return nil
	}
	controlExpiryTick := time.NewTicker(time.Second)
	defer controlExpiryTick.Stop()
	activeModel := strings.TrimSpace(spec.Thread.Model)
	if activeModel == "" {
		activeModel = strings.TrimSpace(spec.Config.Model)
	}
	speed := agent.NewSpeedTracker(time.Now(), "")
	var dec Decoder = a.Codec
	if sc, ok := a.Codec.(StatefulCodec); ok {
		dec = sc.NewDecoder()
	}
	emitUsage := func(now time.Time) error {
		m := speed.Snapshot(now)
		if m.OutputTokens == 0 && m.TotalTokens == 0 && m.ContextTokens == 0 {
			return nil
		}
		speed.MarkEmitted(now, m)
		return sink.Update(agent.Update{
			ID:    "usage",
			Kind:  "usage",
			Title: "Token usage",
			Text:  domain.MarshalUsage(m),
		})
	}

	for {
		select {
		case <-ctx.Done():
			proc.Kill()
			_ = proc.Wait()
			return agent.Result(domain.Interrupted, "Stopped when the application closed."), false
		case <-awaitInit:
			return agent.Result(domain.Failed, "The provider did not initialize its session before the timeout."), false
		case now := <-controlExpiryTick.C:
			if err := expireControls(now); err != nil {
				return agent.Result(domain.Failed, "The runtime could not receive the expired approval response: "+err.Error()), false
			}
		case c, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			switch c.Kind {
			case "cancel":
				proc.Kill()
				_ = proc.Wait()
				return agent.Result(domain.Interrupted, "The managed provider process exited after interruption."), false
			case "approval":
				if pc, ok := pendingControls[c.ID]; ok {
					delete(pendingControls, c.ID)
					if err := replyControl(pc.req, c.Decision); err != nil {
						return agent.Result(domain.Failed, "The runtime could not receive the approval response: "+err.Error()), false
					}
					_ = sink.ApprovalResolved(c.ID, "resolved")
				}
			case "steer":
				if c.ID != "" {
					_ = sink.Update(agent.Update{ID: c.ID, Kind: "steer", Status: "declined"})
				}
			}
		case packet, ok := <-packets:
			if !ok {
				if ctx.Err() != nil {
					return agent.StoppedOutcome(ctx), false
				}
				if reused && allowReuse && !sawAnyPacket {
					return agent.Outcome{}, true
				}
				detail := "Provider exited without a result."
				if err := proc.Wait(); err != nil {
					detail += " " + err.Error()
				}
				return agent.Result(domain.Failed, detail), false
			}
			if packet.Err != nil {
				if ctx.Err() != nil {
					return agent.StoppedOutcome(ctx), false
				}
				if reused && allowReuse && !sawAnyPacket {
					return agent.Outcome{}, true
				}
				return agent.Result(domain.Failed, packet.Err.Error()), false
			}
			e, err := dec.Decode(packet.JSON)
			if err != nil {
				return agent.Result(domain.Failed, err.Error()), false
			}
			if e.Quota != nil {
				if qr, ok := sink.(agent.QuotaReporter); ok {
					qr.ReportQuota(*e.Quota)
				}
			}
			sawAnyPacket = true
			if reused && !received && e.SessionID == "" && sess != nil && sess.sessionID != "" {
				e.SessionID = sess.sessionID
				if e.Model == "" && sess.model != "" {
					e.Model = sess.model
				}
			}
			denied = denied || e.Denied
			if e.SessionID != "" && bound != "" && e.SessionID != bound {
				return agent.Result(domain.Failed, "Provider returned a different session ID."), false
			}
			if !received && e.SessionID != "" {
				bound, received, awaitInit = e.SessionID, true, nil
				if err := sink.Bound(bound, boundModelForSink(e.Model, customBoundModel)); err != nil {
					return agent.Result(domain.Failed, err.Error()), false
				}
				if err := sink.Started(""); err != nil {
					return agent.Result(domain.Failed, err.Error()), false
				}
			} else if received && e.Model != "" {
				if err := sink.Bound(bound, boundModelForSink(e.Model, customBoundModel)); err != nil {
					return agent.Result(domain.Failed, err.Error()), false
				}
			}
			sawStreamDelta := false
			now := time.Now()
			if e.DeltaText != "" {
				speed.RecordDelta(now, e.DeltaText)
				sawStreamDelta = true
			}
			for _, cr := range e.ControlRequests {
				if strings.TrimSpace(cr.RequestID) == "" {
					continue
				}
				if cr.Cancelled {
					for id, pc := range pendingControls {
						if pc.req.RequestID == cr.RequestID {
							_ = sink.ApprovalResolved(id, "expired")
							delete(pendingControls, id)
						}
					}
					continue
				}
				if cr.AutoDecline || len(pendingControls) >= 8 {
					if err := replyControl(cr, "decline"); err != nil {
						return agent.Result(domain.Failed, "The runtime could not receive the declined approval: "+err.Error()), false
					}
					continue
				}
				method := strings.TrimSpace(cr.Method)
				if method == "" {
					method = "item/commandExecution/requestApproval"
				}
				summary := strings.TrimSpace(cr.Summary)
				if summary == "" {
					summary = cr.ToolName
				}
				ttl := 5 * time.Minute
				if method == "item/tool/requestUserInput" {
					ttl = 10 * time.Minute
				}
				appr := agent.ApprovalRequest{
					ID:        domain.ID(),
					ItemID:    cr.ItemID,
					Method:    method,
					Summary:   agent.SafeText(summary, 8000),
					Digest:    domain.Digest(cr.Input),
					ExpiresAt: now.UTC().Add(ttl),
				}
				if err := sink.Approval(appr); err != nil {
					if replyErr := replyControl(cr, "decline"); replyErr != nil {
						return agent.Result(domain.Failed, "The runtime could not receive the declined approval: "+replyErr.Error()), false
					}
					continue
				}
				pendingControls[appr.ID] = pendingControl{req: cr, expires: appr.ExpiresAt}
			}
			for _, st := range e.ChildSteps {
				if st.ParentID == "" || st.Tool == "" {
					continue
				}
				subagentSteps[st.ParentID] = append(subagentSteps[st.ParentID], st)
				if rawIn := toolInputs[st.ParentID]; rawIn != "" {
					enriched := injectSubagentSteps(rawIn, subagentSteps[st.ParentID])
					if err := sink.Update(agent.Update{
						ID:     st.ParentID,
						Kind:   "tool",
						Text:   enriched,
						Status: "inProgress",
					}); err != nil {
						return agent.Result(domain.Failed, err.Error()), false
					}
				}
			}
			for _, update := range e.Updates {
				if update.Kind == "usage" && e.Usage != nil {
					continue
				}
				if update.Kind == "tool" {
					_, seen := seenTools[update.ID]
					if !seen {
						if update.ID != "" {
							seenTools[update.ID] = struct{}{}
						}
						if sawTextInPhase {
							phase++
							sawTextInPhase = false
						}
						if lastAssistantID != "" {
							sawToolAfterAssistant = true
						}
					}
					if update.ID != "" {
						trimmed := strings.TrimSpace(update.Text)
						if update.Title != "" && update.Status == "inProgress" && strings.HasPrefix(trimmed, "{") {
							toolInputs[update.ID] = trimmed
						} else if update.Title == "" && update.Status == "inProgress" {
							// Live progress tick (e.g. Claude tool_progress) must not clobber saved input JSON.
							if saved := toolInputs[update.ID]; saved != "" {
								header := injectSubagentSteps(saved, subagentSteps[update.ID])
								if trimmed == "" {
									update.Text = header
								} else if !strings.HasPrefix(trimmed, header) {
									update.Text = header + "\n" + trimmed
								}
							}
						} else if update.Title == "" {
							// Preserve Claude's original tool_use JSON input (plus any nested subagent steps)
							// when a subsequent tool_result arrives with only output text.
							if saved := toolInputs[update.ID]; saved != "" {
								header := injectSubagentSteps(saved, subagentSteps[update.ID])
								if trimmed == "" {
									update.Text = header
								} else if !strings.HasPrefix(trimmed, header) {
									update.Text = header + "\n" + trimmed
								}
							}
						}
					}
				} else if update.Kind == "assistant" || update.Kind == "reasoning" {
					// Preserve strict chronological ordering across multi-step tool loops:
					// - AGY's final `result` packet emits ID "agy-reply" (!Append). If the
					//   final assistant step was already streamed after the last tool, update
					//   that entry in place; otherwise place it in the current phase after tools.
					// - Claude/AGY block indices reset or collide across tool boundaries, so
					//   prefix subsequent phases (`p1/...`) to keep new Seq strictly after tools.
					if update.Kind == "assistant" && update.ID == "agy-reply" && !update.Append {
						if lastAssistantID != "" && !sawToolAfterAssistant {
							update.ID = lastAssistantID
						} else if phase > 0 {
							update.ID = fmt.Sprintf("p%d/%s", phase, update.ID)
						}
					} else if phase > 0 && update.ID != "" {
						update.ID = fmt.Sprintf("p%d/%s", phase, update.ID)
					}
					if update.Text != "" {
						sawTextInPhase = true
						if update.Kind == "assistant" {
							lastAssistantID = update.ID
							sawToolAfterAssistant = false
						}
					}
				}
				if (update.Kind == "assistant" || update.Kind == "reasoning") && update.Append && update.Text != "" {
					speed.RecordDelta(now, update.Text)
					sawStreamDelta = true
				} else if update.Kind == "tool" {
					if update.Status == "inProgress" {
						speed.PauseGeneration(now)
					} else if update.Status != "" {
						speed.ResumeGeneration(now)
					}
				}
				if err := sink.Update(update); err != nil {
					return agent.Result(domain.Failed, err.Error()), false
				}
			}
			if e.Model != "" {
				activeModel = strings.TrimSpace(e.Model)
			}
			if e.Usage != nil && (e.Usage.TotalTokens > 0 || e.Usage.OutputTokens > 0 || e.Usage.InputTokens > 0 || e.Usage.CacheReadTokens > 0 || e.Usage.CacheWriteTokens > 0 || e.Usage.ContextTokens > 0) {
				u := *e.Usage
				if u.ContextWindow <= 0 {
					u.ContextWindow = domain.InferModelContextWindow(a.Command, activeModel)
				}
				speed.RecordStreamUsage(now, u, e.Result != nil)
				if err := emitUsage(now); err != nil {
					return agent.Result(domain.Failed, err.Error()), false
				}
			} else if sawStreamDelta && speed.ShouldEmit(now) {
				if err := emitUsage(now); err != nil {
					return agent.Result(domain.Failed, err.Error()), false
				}
			}
			if e.Result != nil {
				_ = emitUsage(time.Now())
				if usePool {
					if !received && e.Result.State == domain.Completed {
						return agent.Result(domain.Failed, "Successful result arrived without a provider session ID."), false
					}
					if denied && e.Result.State == domain.Completed {
						return agent.Result(domain.Failed, "The runtime reported a permission denial."), false
					}
					if e.Result.State == domain.Completed && !denied && len(pendingControls) == 0 && received && bound != "" && ctx.Err() == nil && sess.alive() {
						sess.sessionID = bound
						if activeModel != "" {
							sess.model = activeModel
						}
						keep = true
					}
					return *e.Result, false
				}
				exitErr := proc.CloseInputAndWait(ctx, 4*time.Second)
				if !received && e.Result.State == domain.Completed {
					return agent.Result(domain.Failed, "Successful result arrived without a provider session ID."), false
				}
				if denied && e.Result.State == domain.Completed {
					return agent.Result(domain.Failed, "The runtime reported a permission denial."), false
				}
				if exitErr != nil && e.Result.State == domain.Completed {
					return agent.Result(domain.Failed, "Provider did not exit cleanly: "+exitErr.Error()), false
				}
				return *e.Result, false
			}
		}
	}
}

func injectSubagentSteps(rawInput string, steps []SubagentStep) string {
	if len(steps) == 0 {
		return rawInput
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(rawInput), &obj); err != nil || obj == nil {
		return rawInput
	}
	recent := steps
	if len(recent) > 24 {
		recent = recent[len(recent)-24:]
	}
	obj["_steps"] = recent
	obj["_stepCount"] = len(steps)
	b, err := json.Marshal(obj)
	if err != nil {
		return rawInput
	}
	return string(b)
}

func boundModelForSink(eventModel, customBoundModel string) string {
	if strings.TrimSpace(customBoundModel) != "" {
		return customBoundModel
	}
	return eventModel
}

func childEnv(extra []domain.EnvVar) []string {
	return childEnvWithStrip(nil, extra)
}

func childEnvWithStrip(extraStrip []string, extra []domain.EnvVar) []string {
	strip := make([]string, 0, 2+len(extraStrip))
	strip = append(strip, "CLAUDECODE", "CODEX_THREAD_ID")
	strip = append(strip, extraStrip...)
	env := agent.BuildEnv(os.Environ(), strip, extra)
	// Suppress background CLI self-updater during Kephal-managed invocations;
	// updates are surfaced explicitly in Kephal Settings.
	return agent.WithDefaultEnv(env,
		domain.EnvVar{Key: "AGY_CLI_DISABLE_AUTO_UPDATE", Value: "true"},
		domain.EnvVar{Key: "DISABLE_AUTOUPDATER", Value: "1"},
		domain.EnvVar{Key: "PYTHONUTF8", Value: "1"},
		domain.EnvVar{Key: "PYTHONIOENCODING", Value: "utf-8"},
	)
}
