package streamjson

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"strings"
	"time"
	"unicode/utf8"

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

// ConfigurableCodec is optionally implemented by stream-json codecs that
// accept per-runtime launch settings (mode, default model, extra args).
type ConfigurableCodec interface {
	Codec
	ArgsFor(domain.Thread, domain.RuntimeConfig) ([]string, error)
}

type Event struct {
	SessionID, Model string
	Updates          []agent.Update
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
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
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
	info.Version, err = platform.VersionWith(ctx, resolved.Path, resolved.PrefixArgs)
	if err != nil {
		info.Diagnostic = "CLI was found, but its version could not be read."
		return info
	}
	info.Available = true
	info.Diagnostic = "CLI detected. " + a.Restriction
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
	case <-controls:
		return agent.Result(domain.Cancelled, "Cancelled before sending the message.")
	default:
	}
	if err := p.Write(a.Input(spec.Run.Input)); err != nil {
		return agent.Result(domain.NeedsReconcile, "The provider input could not be confirmed.")
	}
	bootTimer := time.NewTimer(45 * time.Second)
	defer bootTimer.Stop()
	awaitInit := bootTimer.C
	bound := spec.Thread.ProviderID
	received := false
	denied := false
	turnStart := time.Now()
	var firstDeltaAt time.Time
	var lastSpeedEmit time.Time
	var asciiChars, nonASCIIRunes float64
	var lastUsage domain.UsageMetrics
	exactUsage := false

	addDelta := func(delta string) {
		if delta == "" {
			return
		}
		if firstDeltaAt.IsZero() {
			firstDeltaAt = time.Now()
		}
		for i := 0; i < len(delta); {
			if delta[i] < utf8.RuneSelf {
				asciiChars++
				i++
				continue
			}
			_, size := utf8.DecodeRuneInString(delta[i:])
			nonASCIIRunes++
			i += size
		}
	}
	estTokens := func() int64 {
		est := asciiChars/4.0 + nonASCIIRunes/1.5
		if est < 1 {
			return 0
		}
		return int64(math.Round(est))
	}
	genElapsed := func() time.Duration {
		base := firstDeltaAt
		if base.IsZero() {
			base = turnStart
		}
		d := time.Since(base)
		if d < 150*time.Millisecond {
			d = 150 * time.Millisecond
		}
		return d
	}

	for {
		select {
		case <-ctx.Done():
			return agent.Result(domain.NeedsReconcile, ctx.Err().Error())
		case <-awaitInit:
			return agent.Result(domain.NeedsReconcile, "The provider did not initialize its session before the timeout.")
		case c := <-controls:
			if c.Kind == "cancel" {
				p.Kill()
				_ = p.Wait()
				return agent.Result(domain.Interrupted, "The managed provider process exited after interruption.")
			}
		case packet, ok := <-p.Packets:
			if !ok {
				detail := "Provider exited without a result."
				if err := p.Wait(); err != nil {
					detail += " " + err.Error()
				}
				return agent.Result(domain.NeedsReconcile, detail)
			}
			if packet.Err != nil {
				return agent.Result(domain.NeedsReconcile, packet.Err.Error())
			}
			e, err := a.Decode(packet.JSON)
			if err != nil {
				return agent.Result(domain.NeedsReconcile, err.Error())
			}
			denied = denied || e.Denied
			if e.SessionID != "" && bound != "" && e.SessionID != bound {
				return agent.Result(domain.NeedsReconcile, "Provider returned a different session ID.")
			}
			if !received && e.SessionID != "" {
				bound, received, awaitInit = e.SessionID, true, nil
				if err := sink.Bound(bound, e.Model); err != nil {
					return agent.Result(domain.NeedsReconcile, err.Error())
				}
				if err := sink.Started(""); err != nil {
					return agent.Result(domain.NeedsReconcile, err.Error())
				}
			} else if received && e.Model != "" {
				if err := sink.Bound(bound, e.Model); err != nil {
					return agent.Result(domain.NeedsReconcile, err.Error())
				}
			}
			sawAssistantDelta := false
			for _, update := range e.Updates {
				if update.Kind == "usage" && e.Usage != nil {
					continue
				}
				if update.Kind == "assistant" && update.Append && update.Text != "" {
					addDelta(update.Text)
					sawAssistantDelta = true
				}
				if err := sink.Update(update); err != nil {
					return agent.Result(domain.NeedsReconcile, err.Error())
				}
			}
			if e.Usage != nil && (e.Usage.TotalTokens > 0 || e.Usage.OutputTokens > 0) {
				m := *e.Usage
				if m.OutputTokens == 0 {
					m.OutputTokens = estTokens()
					m.Estimated = m.OutputTokens > 0
				}
				if m.TotalTokens == 0 && (m.InputTokens > 0 || m.OutputTokens > 0) {
					m.TotalTokens = m.InputTokens + m.OutputTokens
				}
				elapsed := genElapsed()
				if m.OutputTokens > 0 && elapsed > 0 {
					m.TokensPerSec = float64(m.OutputTokens) / elapsed.Seconds()
					m.DurationMs = elapsed.Milliseconds()
				}
				exactUsage = true
				lastUsage = m
				lastSpeedEmit = time.Now()
				if err := sink.Update(agent.Update{
					ID:    "usage",
					Kind:  "usage",
					Title: "Token usage",
					Text:  domain.MarshalUsage(m),
				}); err != nil {
					return agent.Result(domain.NeedsReconcile, err.Error())
				}
			} else if sawAssistantDelta {
				now := time.Now()
				if lastSpeedEmit.IsZero() || now.Sub(lastSpeedEmit) >= 350*time.Millisecond {
					if outTok := estTokens(); outTok >= 4 {
						elapsed := genElapsed()
						m := lastUsage
						if !exactUsage || outTok > m.OutputTokens {
							m.OutputTokens = outTok
							m.Estimated = !exactUsage
						}
						m.TokensPerSec = float64(m.OutputTokens) / elapsed.Seconds()
						m.DurationMs = elapsed.Milliseconds()
						lastUsage = m
						lastSpeedEmit = now
						if err := sink.Update(agent.Update{
							ID:    "usage",
							Kind:  "usage",
							Title: "Token usage",
							Text:  domain.MarshalUsage(m),
						}); err != nil {
							return agent.Result(domain.NeedsReconcile, err.Error())
						}
					}
				}
			}
			if e.Result != nil {
				if !exactUsage {
					if outTok := estTokens(); outTok > 0 {
						elapsed := genElapsed()
						m := domain.UsageMetrics{
							OutputTokens: outTok,
							TokensPerSec: float64(outTok) / elapsed.Seconds(),
							DurationMs:   elapsed.Milliseconds(),
							Estimated:    true,
						}
						_ = sink.Update(agent.Update{
							ID:    "usage",
							Kind:  "usage",
							Title: "Token usage",
							Text:  domain.MarshalUsage(m),
						})
					}
				}
				exitErr := p.CloseInputAndWait(ctx, 4*time.Second)
				if !received && e.Result.State == domain.Completed {
					return agent.Result(domain.NeedsReconcile, "Successful result arrived without a provider session ID.")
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

func childEnv(extra []domain.EnvVar) []string {
	return agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID"}, extra)
}
