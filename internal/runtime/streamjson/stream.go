package streamjson

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
	"akivli/internal/runtime/stdio"
)

type Codec interface {
	Name() string
	Args(domain.Thread) []string
	Input(string) any
	Decode(json.RawMessage) (Event, error)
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

// ModelProber is optionally implemented by stream-json codecs that can query
// the local CLI for its real live model catalog.
type ModelProber interface {
	ProbeModels(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) []domain.ModelInfo
}

type SubagentStep struct {
	ParentID string `json:"-"`
	Tool     string `json:"tool"`
	Target   string `json:"target,omitempty"`
	Status   string `json:"status,omitempty"`
}

type Event struct {
	SessionID, Model string
	Updates          []agent.Update
	ChildSteps       []SubagentStep
	Usage            *domain.UsageMetrics
	Result           *agent.Outcome
	Denied           bool
}

type Adapter struct {
	Codec
	Command, Executable, Restriction string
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

	// Run --version and live model discovery concurrently to cut cold-probe latency.
	var (
		ver    string
		verErr error
		models []domain.ModelInfo
		wg     sync.WaitGroup
	)
	wg.Go(func() {
		ver, verErr = platform.VersionWith(ctx, resolved.Path, resolved.PrefixArgs)
	})
	if mp, ok := a.Codec.(ModelProber); ok {
		wg.Go(func() {
			models = mp.ProbeModels(ctx, resolved, cfg)
		})
	}
	wg.Wait()
	if verErr != nil {
		info.Diagnostic = "CLI was found, but its version could not be read."
		return info
	}
	info.Version = ver
	info.Available = true
	info.Diagnostic = "CLI detected. " + a.Restriction
	info.Models = models
	return info
}

func (a Adapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	resolved, err := a.resolve(spec.Config)
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	args, err := a.buildArgs(spec.Thread, spec.Config)
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	fullArgs := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	fullArgs = append(fullArgs, resolved.PrefixArgs...)
	fullArgs = append(fullArgs, args...)
	p, err := stdio.Open(ctx, resolved.Path, spec.Thread.Worktree, fullArgs, childEnv(spec.Config.Env))
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	defer p.Close()
	select {
	case <-ctx.Done():
		p.Kill()
		_ = p.Wait()
		return agent.Result(domain.Interrupted, "Stopped when the application closed.")
	case c := <-controls:
		if c.Kind == "cancel" {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message.")
		}
	default:
	}
	var inputPayload any
	if rc, ok := a.Codec.(RichInputCodec); ok && len(spec.Run.Attachments) > 0 {
		inputPayload = rc.InputWithAttachments(spec.Run.Input, spec.Run.Attachments)
	} else {
		inputPayload = a.Input(spec.Run.Input)
	}
	if err := p.Write(inputPayload); err != nil {
		if ctx.Err() != nil {
			return agent.Result(domain.Interrupted, "Stopped when the application closed.")
		}
		return agent.Result(domain.Failed, "The provider input could not be confirmed.")
	}
	bootTimer := time.NewTimer(45 * time.Second)
	defer bootTimer.Stop()
	awaitInit := bootTimer.C
	bound := spec.Thread.ProviderID
	received := false
	denied := false
	phase := 0
	sawTextInPhase := false
	lastAssistantID := ""
	sawToolAfterAssistant := false
	seenTools := make(map[string]struct{}, 8)
	toolInputs := make(map[string]string, 8)
	subagentSteps := make(map[string][]SubagentStep, 4)
	speed := agent.NewSpeedTracker(time.Now(), "")
	emitUsage := func(now time.Time) error {
		m := speed.Snapshot(now)
		if m.OutputTokens == 0 && m.TotalTokens == 0 {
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
			p.Kill()
			_ = p.Wait()
			return agent.Result(domain.Interrupted, "Stopped when the application closed.")
		case <-awaitInit:
			return agent.Result(domain.Failed, "The provider did not initialize its session before the timeout.")
		case c := <-controls:
			if c.Kind == "cancel" {
				p.Kill()
				_ = p.Wait()
				return agent.Result(domain.Interrupted, "The managed provider process exited after interruption.")
			}
		case packet, ok := <-p.Packets:
			if !ok {
				if ctx.Err() != nil {
					return agent.Result(domain.Interrupted, "Stopped when the application closed.")
				}
				detail := "Provider exited without a result."
				if err := p.Wait(); err != nil {
					detail += " " + err.Error()
				}
				return agent.Result(domain.Failed, detail)
			}
			if packet.Err != nil {
				if ctx.Err() != nil {
					return agent.Result(domain.Interrupted, "Stopped when the application closed.")
				}
				return agent.Result(domain.Failed, packet.Err.Error())
			}
			e, err := a.Decode(packet.JSON)
			if err != nil {
				return agent.Result(domain.Failed, err.Error())
			}
			denied = denied || e.Denied
			if e.SessionID != "" && bound != "" && e.SessionID != bound {
				return agent.Result(domain.Failed, "Provider returned a different session ID.")
			}
			if !received && e.SessionID != "" {
				bound, received, awaitInit = e.SessionID, true, nil
				if err := sink.Bound(bound, e.Model); err != nil {
					return agent.Result(domain.Failed, err.Error())
				}
				if err := sink.Started(""); err != nil {
					return agent.Result(domain.Failed, err.Error())
				}
			} else if received && e.Model != "" {
				if err := sink.Bound(bound, e.Model); err != nil {
					return agent.Result(domain.Failed, err.Error())
				}
			}
			sawStreamDelta := false
			now := time.Now()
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
						return agent.Result(domain.Failed, err.Error())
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
					return agent.Result(domain.Failed, err.Error())
				}
			}
			if e.Usage != nil && (e.Usage.TotalTokens > 0 || e.Usage.OutputTokens > 0) {
				speed.RecordStreamTotalUsage(now, e.Usage.OutputTokens, e.Usage.InputTokens, e.Usage.TotalTokens)
				if err := emitUsage(now); err != nil {
					return agent.Result(domain.Failed, err.Error())
				}
			} else if sawStreamDelta && speed.ShouldEmit(now) {
				if err := emitUsage(now); err != nil {
					return agent.Result(domain.Failed, err.Error())
				}
			}
			if e.Result != nil {
				_ = emitUsage(time.Now())
				exitErr := p.CloseInputAndWait(ctx, 4*time.Second)
				if !received && e.Result.State == domain.Completed {
					return agent.Result(domain.Failed, "Successful result arrived without a provider session ID.")
				}
				if denied && e.Result.State == domain.Completed {
					return agent.Result(domain.Failed, "The runtime reported a permission denial.")
				}
				if exitErr != nil && e.Result.State == domain.Completed {
					return agent.Result(domain.Failed, "Provider did not exit cleanly: "+exitErr.Error())
				}
				return *e.Result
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

func childEnv(extra []domain.EnvVar) []string {
	return agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID"}, extra)
}
