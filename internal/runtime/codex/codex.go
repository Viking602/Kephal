package codex

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"sync"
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
	if mode == domain.ModeFullAccess {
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
	case domain.ModeFullAccess:
		params["approvalPolicy"] = "never"
		params["sandbox"] = "danger-full-access"
	case domain.ModeAuto:
		params["approvalPolicy"] = "on-request"
		params["approvalsReviewer"] = "auto_review"
		params["sandbox"] = "workspace-write"
	case domain.ModeAutoAcceptEdits:
		params["approvalPolicy"] = "on-request"
		params["approvalsReviewer"] = "user"
		params["sandbox"] = "workspace-write"
	default: // ModeApprovalRequired
		params["approvalPolicy"] = "untrusted"
		params["approvalsReviewer"] = "user"
		params["sandbox"] = "read-only"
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
	ctx, cancel := context.WithTimeout(parent, 20*time.Second)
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

	// Run --version in parallel with starting codex app-server to reduce cold-probe time.
	var (
		ver    string
		verErr error
		verWg  sync.WaitGroup
	)
	verWg.Go(func() {
		ver, verErr = platform.VersionWith(ctx, resolved.Path, resolved.PrefixArgs)
	})

	probeArgs := append(append([]string(nil), resolved.PrefixArgs...), "app-server", "--listen", "stdio://")
	env := codexEnv(cfg.Env)
	p, err := stdio.Open(ctx, resolved.Path, "", probeArgs, env)
	if err != nil {
		verWg.Wait()
		info.Version = ver
		info.Diagnostic = agent.SafeText(err.Error(), 400)
		return info
	}
	defer p.Close()
	rpc := connect(ctx, p)
	if err := initialize(ctx, rpc); err != nil {
		verWg.Wait()
		info.Version = ver
		info.Diagnostic = "Codex app-server did not complete its stdio handshake: " + agent.SafeText(err.Error(), 400)
		return info
	}
	// Discover live models and user config defaults concurrently BEFORE account/read, because
	// account/read can stall 15s+ on workspace routing discovery and starve model/list.
	var (
		models      []domain.ModelInfo
		cfgDefaults ConfigDefaults
		hasDefaults bool
		metaWg      sync.WaitGroup
	)
	metaWg.Go(func() {
		models = listModels(ctx, rpc)
	})
	metaWg.Go(func() {
		cfgDefaults, hasDefaults = readConfigDefaults(ctx, rpc)
	})
	metaWg.Wait()
	if hasDefaults {
		models = ApplyConfigDefaults(models, cfgDefaults)
	}
	info.Models = models

	accCtx, accCancel := context.WithTimeout(ctx, 900*time.Millisecond)
	var account struct {
		Account            json.RawMessage `json:"account"`
		RequiresOpenaiAuth bool            `json:"requiresOpenaiAuth"`
	}
	if err := rpc.call(accCtx, "account/read", map[string]bool{"refreshToken": false}, &account); err != nil {
		info.Diagnostic = "The app-server handshake passed. Authentication could not be determined."
	} else if account.RequiresOpenaiAuth && (len(account.Account) == 0 || string(account.Account) == "null") {
		info.Diagnostic = "The app-server handshake passed. Sign in with the official Codex CLI if required."
	} else {
		info.Diagnostic = "The app-server handshake passed."
	}
	accCancel()

	verWg.Wait()
	if verErr != nil {
		info.Diagnostic = "Could not read the Codex CLI version."
		return info
	}
	info.Version = ver
	info.Available = true
	return info
}

// ConfigDefaults holds user-level defaults read from Codex app-server `config/read`.
type ConfigDefaults struct {
	Model       string
	Effort      domain.EffortLevel
	ServiceTier domain.ServiceTier
}

// ParseModelListPage decodes one Codex app-server model/list result payload into
// live ModelInfo entries (filtering out hidden models) plus the pagination cursor.
func ParseModelListPage(raw json.RawMessage) ([]domain.ModelInfo, string, error) {
	var page struct {
		Data []struct {
			ID                        string `json:"id"`
			Model                     string `json:"model"`
			DisplayName               string `json:"displayName"`
			Description               string `json:"description"`
			Hidden                    bool   `json:"hidden"`
			IsDefault                 bool   `json:"isDefault"`
			DefaultReasoningEffort    string `json:"defaultReasoningEffort"`
			SupportedReasoningEfforts []struct {
				ReasoningEffort string `json:"reasoningEffort"`
			} `json:"supportedReasoningEfforts"`
			AdditionalSpeedTiers []string `json:"additionalSpeedTiers"`
			ServiceTiers         []struct {
				ID          string `json:"id"`
				Name        string `json:"name"`
				Description string `json:"description"`
			} `json:"serviceTiers"`
			DefaultServiceTier string `json:"defaultServiceTier"`
		} `json:"data"`
		NextCursor string `json:"nextCursor"`
	}
	if err := json.Unmarshal(raw, &page); err != nil {
		return nil, "", err
	}
	out := make([]domain.ModelInfo, 0, len(page.Data))
	seen := make(map[string]struct{}, len(page.Data))
	for _, item := range page.Data {
		if item.Hidden {
			continue
		}
		id := strings.TrimSpace(item.Model)
		if id == "" {
			id = strings.TrimSpace(item.ID)
		}
		if id == "" {
			continue
		}
		key := strings.ToLower(id)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		name := strings.TrimSpace(item.DisplayName)
		if name == "" {
			name = id
		}
		var efforts []domain.EffortLevel
		seenEff := make(map[domain.EffortLevel]struct{}, len(item.SupportedReasoningEfforts))
		for _, e := range item.SupportedReasoningEfforts {
			lvl := domain.NormalizeEffortLevel(domain.EffortLevel(e.ReasoningEffort))
			if lvl == domain.EffortDefault {
				continue
			}
			if _, ok := seenEff[lvl]; ok {
				continue
			}
			seenEff[lvl] = struct{}{}
			efforts = append(efforts, lvl)
		}

		// Parse real per-model speed tiers from serviceTiers (falling back to additionalSpeedTiers).
		var serviceTiers []domain.ServiceTierOption
		seenTiers := make(map[domain.ServiceTier]struct{}, 4)
		addTier := func(rawID, tierName, desc string) {
			t := domain.NormalizeServiceTier(domain.ServiceTier(rawID))
			if t == domain.TierDefault || t == domain.TierStandard {
				return
			}
			if _, ok := seenTiers[t]; ok {
				return
			}
			seenTiers[t] = struct{}{}
			if strings.TrimSpace(tierName) == "" {
				if t == domain.TierFast {
					tierName = "Fast"
				} else if t == domain.TierUltrafast {
					tierName = "Ultrafast"
				}
			}
			serviceTiers = append(serviceTiers, domain.ServiceTierOption{
				Tier:        t,
				Name:        strings.TrimSpace(tierName),
				Description: strings.TrimSpace(desc),
			})
		}
		if len(item.ServiceTiers) > 0 {
			for _, st := range item.ServiceTiers {
				addTier(st.ID, st.Name, st.Description)
			}
		} else {
			for _, rawTier := range item.AdditionalSpeedTiers {
				addTier(rawTier, "", "")
			}
		}
		if len(serviceTiers) > 0 {
			serviceTiers = append([]domain.ServiceTierOption{{
				Tier: domain.TierStandard,
				Name: "Standard",
			}}, serviceTiers...)
		}

		defTier := domain.TierStandard
		if normDef := domain.NormalizeServiceTier(domain.ServiceTier(item.DefaultServiceTier)); normDef != domain.TierDefault {
			for _, st := range serviceTiers {
				if st.Tier == normDef {
					defTier = normDef
					break
				}
			}
		}

		out = append(out, domain.ModelInfo{
			ID:                 id,
			Name:               name,
			Description:        strings.TrimSpace(item.Description),
			IsDefault:          item.IsDefault,
			Efforts:            efforts,
			DefaultEffort:      domain.NormalizeEffortLevel(domain.EffortLevel(item.DefaultReasoningEffort)),
			ServiceTiers:       serviceTiers,
			DefaultServiceTier: defTier,
		})
	}
	return out, strings.TrimSpace(page.NextCursor), nil
}

// ApplyConfigDefaults overlays user-configured Codex CLI defaults (from `config/read`)
// onto the discovered model catalog whenever each model supports the configured value.
func ApplyConfigDefaults(models []domain.ModelInfo, cfg ConfigDefaults) []domain.ModelInfo {
	if len(models) == 0 {
		return models
	}
	out := make([]domain.ModelInfo, len(models))
	copy(out, models)

	if cfgModel := strings.TrimSpace(cfg.Model); cfgModel != "" {
		matchedIdx := -1
		for i := range out {
			if out[i].MatchesID(cfgModel) {
				matchedIdx = i
				break
			}
		}
		if matchedIdx >= 0 {
			for i := range out {
				out[i].IsDefault = (i == matchedIdx)
			}
		}
	}

	for i := range out {
		if cfg.Effort != domain.EffortDefault && out[i].SupportsEffort(cfg.Effort) {
			out[i].DefaultEffort = cfg.Effort
		}
		if cfg.ServiceTier != domain.TierDefault && out[i].SupportsServiceTier(cfg.ServiceTier) {
			out[i].DefaultServiceTier = cfg.ServiceTier
		}
	}
	return out
}

func readConfigDefaults(ctx context.Context, r *rpc) (ConfigDefaults, bool) {
	var resp struct {
		Config struct {
			Model                string `json:"model"`
			ModelReasoningEffort string `json:"model_reasoning_effort"`
			ServiceTier          string `json:"service_tier"`
		} `json:"config"`
	}
	if err := r.call(ctx, "config/read", map[string]any{"includeLayers": false}, &resp); err != nil {
		return ConfigDefaults{}, false
	}
	return ConfigDefaults{
		Model:       strings.TrimSpace(resp.Config.Model),
		Effort:      domain.NormalizeEffortLevel(domain.EffortLevel(resp.Config.ModelReasoningEffort)),
		ServiceTier: domain.NormalizeServiceTier(domain.ServiceTier(resp.Config.ServiceTier)),
	}, true
}

func codexEnv(extra []domain.EnvVar) []string {
	env := agent.BuildEnv(os.Environ(), []string{"CODEX_THREAD_ID", agent.ToolTokenEnv}, extra)
	// Preserve a desktop originator so Codex app-server's startup refresh does not
	// overwrite ~/.codex/models_cache.json with plain-CLI stripped models.
	hasOriginator := false
	for _, kv := range env {
		if strings.HasPrefix(kv, "CODEX_INTERNAL_ORIGINATOR_OVERRIDE=") {
			hasOriginator = true
			break
		}
	}
	if !hasOriginator {
		env = append(env, "CODEX_INTERNAL_ORIGINATOR_OVERRIDE=Akivli")
	}
	return env
}

func listModels(ctx context.Context, r *rpc) []domain.ModelInfo {
	var all []domain.ModelInfo
	seen := make(map[string]struct{})
	cursor := ""
	for range 5 {
		params := map[string]any{}
		if cursor != "" {
			params["cursor"] = cursor
		}
		var raw json.RawMessage
		if err := r.call(ctx, "model/list", params, &raw); err != nil {
			break
		}
		pageModels, nextCursor, err := ParseModelListPage(raw)
		if err != nil {
			break
		}
		for _, m := range pageModels {
			key := strings.ToLower(m.ID)
			if _, dup := seen[key]; dup {
				continue
			}
			seen[key] = struct{}{}
			all = append(all, m)
		}
		if nextCursor == "" || nextCursor == cursor {
			break
		}
		cursor = nextCursor
	}
	return all
}

func open(ctx context.Context, resolved platform.ResolvedExecutable, cwd string, args []string, cfg domain.RuntimeConfig, tool *agent.ToolAccess) (*stdio.Process, error) {
	fullArgs := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	fullArgs = append(fullArgs, resolved.PrefixArgs...)
	fullArgs = append(fullArgs, args...)
	env := codexEnv(cfg.Env)
	if tool != nil {
		env = append(env, agent.ToolTokenEnv+"="+tool.Token)
	}
	return stdio.Open(ctx, resolved.Path, cwd, fullArgs, env)
}

func initialize(ctx context.Context, r *rpc) error {
	err := r.call(ctx, "initialize", map[string]any{
		"clientInfo": map[string]string{
			"name": "akivli", "title": "akivli", "version": "0.1.0",
		},
		"capabilities": map[string]any{
			"experimentalApi": true,
		},
	}, nil)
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
		if ctx.Err() != nil {
			return stoppedOnShutdown()
		}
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
		if ctx.Err() != nil {
			return stoppedOnShutdown()
		}
		return fail(err)
	}
	if thread.Thread.ID == "" || (spec.Thread.ProviderID != "" && spec.Thread.ProviderID != thread.Thread.ID) {
		return fail(errors.New("Codex did not return the expected session ID"))
	}
	if err := sink.Bound(thread.Thread.ID, thread.Model); err != nil {
		if ctx.Err() != nil {
			return stoppedOnShutdown()
		}
		return fail(err)
	}
	select {
	case <-ctx.Done():
		return stoppedOnShutdown()
	case control := <-controls:
		if control.Kind == "cancel" {
			return agent.Result(domain.Cancelled, "Cancelled before the user message reached Codex.")
		}
	default:
	}

	turnInputs := make([]map[string]any, 0, 1+len(spec.Run.Attachments))
	if strings.TrimSpace(spec.Run.Input) != "" {
		turnInputs = append(turnInputs, map[string]any{"type": "text", "text": spec.Run.Input})
	} else if len(spec.Run.Attachments) > 0 {
		turnInputs = append(turnInputs, map[string]any{"type": "text", "text": "Please inspect the attached image(s)."})
	}
	for _, att := range spec.Run.Attachments {
		if p := strings.TrimSpace(att.Path); p != "" {
			turnInputs = append(turnInputs, map[string]any{"type": "localImage", "path": p})
		}
	}
	turnParams := map[string]any{
		"threadId": thread.Thread.ID, "clientUserMessageId": spec.Run.ID,
		"input": turnInputs,
	}
	if model, ok := params["model"].(string); ok && model != "" {
		turnParams["model"] = model
	}
	if effort := domain.EffectiveEffort(spec.Thread.Effort, spec.Config.Effort); effort != "" {
		turnParams["effort"] = string(effort)
	}
	explicitStd := domain.NormalizeServiceTier(spec.Thread.ServiceTier) == domain.TierStandard ||
		(strings.TrimSpace(string(spec.Thread.ServiceTier)) == "" && domain.NormalizeServiceTier(spec.Config.ServiceTier) == domain.TierStandard)
	tier := domain.EffectiveServiceTier(spec.Thread.ServiceTier, spec.Config.ServiceTier)
	if tier == domain.TierFast || tier == domain.TierUltrafast {
		turnParams["serviceTier"] = string(tier)
	} else if explicitStd {
		turnParams["serviceTier"] = "default"
		if spec.Thread.ProviderID != "" {
			turnParams["serviceTierForTurn"] = "default"
		}
	} else if spec.Thread.ProviderID != "" {
		// Explicitly reset resumed thread turns to standard speed per Codex app-server TurnStartParams.
		turnParams["serviceTierForTurn"] = "default"
	}
	turnStartedAt := time.Now()
	var started struct{ Turn turn }
	if err := r.call(boot, "turn/start", turnParams, &started); err != nil {
		if ctx.Err() != nil {
			return stoppedOnShutdown()
		}
		var rejected *rpcError
		if errors.As(err, &rejected) {
			return fail(err)
		}
		return fail(fmt.Errorf("turn/start confirmation was lost: %w", err))
	}
	if started.Turn.ID == "" {
		return fail(errors.New("Codex accepted the request without a turn ID"))
	}
	if err := sink.Started(started.Turn.ID); err != nil {
		if ctx.Err() != nil {
			return stoppedOnShutdown()
		}
		return fail(err)
	}
	return (&run{
		rpc: r, thread: thread.Thread.ID, turn: started.Turn.ID, sink: sink,
		pending: make(map[string]pendingApproval),
		speed:   agent.NewSpeedTracker(turnStartedAt, string(tier)),
	}).stream(ctx, controls)
}

func fail(err error) agent.Outcome {
	if err == nil {
		return agent.Result(domain.Failed, "Codex exited before completing the turn.")
	}
	return agent.Result(domain.Failed, err.Error())
}

func stoppedOnShutdown() agent.Outcome {
	return agent.Result(domain.Interrupted, "Stopped when the application closed.")
}

func unknown(err error) agent.Outcome { return fail(err) }

type pendingApproval struct {
	wireID    json.RawMessage
	expires   time.Time
	canAccept bool
}

type run struct {
	*rpc
	thread, turn string
	sink         agent.Sink
	pending      map[string]pendingApproval
	cancelling   bool
	speed        *agent.SpeedTracker
}

func (r *run) stream(ctx context.Context, controls <-chan agent.Control) agent.Outcome {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	var stopAfter <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			return stoppedOnShutdown()
		case <-stopAfter:
			return agent.Result(domain.Interrupted, "Stopped after waiting for Codex to interrupt.")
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
				if ctx.Err() != nil {
					return stoppedOnShutdown()
				}
				if r.cancelling {
					return agent.Result(domain.Interrupted, "Codex confirmed interruption.")
				}
				return fail(r.readErr)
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
