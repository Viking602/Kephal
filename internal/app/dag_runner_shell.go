package app

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/workspace"
)

const osc7577TokenEnv = "OSC7577_TOKEN"

type dagShellRunner struct{}

func (r *dagShellRunner) Run(ctx context.Context, attempt nodeAttemptSpec) ([]string, string, []string, error) {
	propsJSON, err := json.Marshal(attempt.Props)
	if err != nil {
		propsJSON = []byte("{}")
	}
	env := agent.BuildEnv(
		os.Environ(),
		[]string{agent.ToolTokenEnv, osc7577TokenEnv},
		[]domain.EnvVar{
			{Key: "KEPHAL_NODE_PROPS_JSON", Value: string(propsJSON)},
			{Key: "KEPHAL_RUN_DIR", Value: attempt.RunDir},
			{Key: "KEPHAL_ARTIFACTS_DIR", Value: attempt.ArtifactsDir},
			{Key: "KEPHAL_DAG_DEPTH", Value: strconv.Itoa(attempt.Depth)},
		},
	)

	var (
		fullOutput  strings.Builder
		output      string
		exitCode    int
		interrupted bool
		signaled    bool
		runErr      error
	)
	collect := func(chunk string) {
		fullOutput.WriteString(chunk)
	}

	if cmdText := strings.TrimSpace(attempt.Node.Prompt); cmdText != "" {
		output, exitCode, interrupted, signaled, runErr = workspace.VerifyWithEnv(ctx, attempt.Cwd, cmdText, env, nil, collect)
	} else if len(attempt.Node.Command) > 0 {
		argv := slices.Clone(attempt.Node.Command)
		if attempt.Node.PluginDir == "" && strings.TrimSpace(attempt.Node.ScriptName) != "" && attempt.Node.ScriptBody != "" {
			base := filepath.Base(attempt.Node.ScriptName)
			pluginTmpDir := filepath.Join(attempt.AttemptDir, "_plugin")
			if mkErr := os.MkdirAll(pluginTmpDir, 0o700); mkErr != nil {
				return nil, "", nil, mkErr
			}
			scriptPath := filepath.Join(pluginTmpDir, base)
			if wErr := os.WriteFile(scriptPath, []byte(attempt.Node.ScriptBody), 0o700); wErr != nil {
				return nil, "", nil, wErr
			}
			for i, a := range argv {
				if a == base || a == "./"+base {
					argv[i] = scriptPath
				}
			}
		}
		output, exitCode, interrupted, signaled, runErr = workspace.VerifyArgvWithEnv(ctx, attempt.Cwd, argv, env, nil, collect)
	} else {
		return nil, "", nil, fmt.Errorf("shell node %q has neither prompt command nor plugin runner.command", attempt.Node.ID)
	}

	rawOut := fullOutput.String()
	if rawOut == "" {
		rawOut = output
	}
	if attempt.AttemptDir != "" {
		_ = os.MkdirAll(attempt.AttemptDir, 0o700)
		_ = os.WriteFile(filepath.Join(attempt.AttemptDir, "output.md"), []byte(rawOut), 0o600)
	}

	if errors.Is(runErr, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return nil, truncateDAGSummary(rawOut, dagNodeSummaryMaxRunes), nil, fmt.Errorf("shell node %q timed out", attempt.Node.ID)
	}
	if interrupted {
		return nil, truncateDAGSummary(rawOut, dagNodeSummaryMaxRunes), nil, fmt.Errorf("shell node %q interrupted", attempt.Node.ID)
	}
	if runErr != nil {
		return nil, truncateDAGSummary(rawOut, dagNodeSummaryMaxRunes), nil, runErr
	}

	// Infrastructure errors (126, 127, signal termination, negative exit) are NEVER mapped to business ports.
	if signaled || exitCode < 0 || exitCode == 126 || exitCode == 127 {
		return nil, truncateDAGSummary(rawOut, dagNodeSummaryMaxRunes), nil,
			fmt.Errorf("shell node %q failed with infrastructure exit status %d (signaled=%v)", attempt.Node.ID, exitCode, signaled)
	}

	// 1. Last non-empty line JSON with "port" or "ports" takes priority.
	if ports, jsonSummary, arts, ok := parseShellLastLinePortJSON(rawOut); ok {
		summary := jsonSummary
		if summary == "" {
			summary = summarizeShellOutput(rawOut, exitCode)
		}
		return ports, truncateDAGSummary(summary, dagNodeSummaryMaxRunes), arts, nil
	}

	// 2. Fallback exit-code mapping only when len(Outputs) <= 2.
	outs := attempt.Node.Outputs
	if len(outs) > 2 {
		return nil, truncateDAGSummary(rawOut, dagNodeSummaryMaxRunes), nil,
			fmt.Errorf("shell node %q has %d outputs (>2) and must emit last-line JSON with port/ports (exit=%d)", attempt.Node.ID, len(outs), exitCode)
	}
	if len(outs) == 0 {
		return nil, truncateDAGSummary(rawOut, dagNodeSummaryMaxRunes), nil,
			fmt.Errorf("shell node %q declares no outputs", attempt.Node.ID)
	}

	summary := summarizeShellOutput(rawOut, exitCode)
	if exitCode == 0 {
		return []string{outs[0]}, truncateDAGSummary(summary, dagNodeSummaryMaxRunes), nil, nil
	}
	if len(outs) == 2 {
		return []string{outs[1]}, truncateDAGSummary(summary, dagNodeSummaryMaxRunes), nil, nil
	}
	return nil, truncateDAGSummary(rawOut, dagNodeSummaryMaxRunes), nil,
		fmt.Errorf("shell node %q exited with code %d and has only 1 output port", attempt.Node.ID, exitCode)
}

func parseShellLastLinePortJSON(raw string) (ports []string, summary string, artifacts []string, ok bool) {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	last := ""
	for i := len(lines) - 1; i >= 0; i-- {
		if t := strings.TrimSpace(lines[i]); t != "" {
			last = t
			break
		}
	}
	if !strings.HasPrefix(last, "{") || !strings.HasSuffix(last, "}") {
		return nil, "", nil, false
	}
	var doc struct {
		Port      string   `json:"port"`
		Ports     []string `json:"ports"`
		Summary   string   `json:"summary"`
		Artifacts []string `json:"artifacts"`
	}
	if err := json.Unmarshal([]byte(last), &doc); err != nil {
		return nil, "", nil, false
	}
	var out []string
	for _, p := range doc.Ports {
		if p = strings.TrimSpace(p); p != "" && !slices.Contains(out, p) {
			out = append(out, p)
		}
	}
	if p := strings.TrimSpace(doc.Port); p != "" && !slices.Contains(out, p) {
		out = append(out, p)
	}
	if len(out) == 0 {
		return nil, "", nil, false
	}
	return out, strings.TrimSpace(doc.Summary), doc.Artifacts, true
}

func summarizeShellOutput(raw string, exitCode int) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return fmt.Sprintf("command exited with code %d", exitCode)
	}
	return trimmed
}
