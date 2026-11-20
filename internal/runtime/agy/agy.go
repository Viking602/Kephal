package agy

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
	"akivli/internal/runtime/streamjson"
)

type Codec struct{}

func Adapter(exe string) streamjson.Adapter {
	return streamjson.Adapter{Codec: Codec{}, Command: "agy", Executable: exe,
		Restriction: "Supports supervised, auto-accept edits, auto, and full-access modes."}
}

func (Codec) Name() string { return "AGY" }

func (c Codec) Args(t domain.Thread) []string {
	args, _ := c.ArgsFor(t, domain.RuntimeConfig{})
	return args
}

func (Codec) ArgsFor(t domain.Thread, cfg domain.RuntimeConfig) ([]string, error) {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	args := []string{"--input-format", "stream-json", "--output-format", "stream-json"}
	switch mode {
	case domain.ModeFullAccess:
		args = append(args, "--dangerously-skip-permissions")
	case domain.ModeAuto:
		args = append(args, "--mode", "auto")
	case domain.ModeAutoAcceptEdits:
		args = append(args, "--mode", "accept-edits")
	}
	if t.ProviderID != "" {
		args = append(args, "--conversation", t.ProviderID)
	}
	model := strings.TrimSpace(t.Model)
	if model == "" {
		model = strings.TrimSpace(cfg.Model)
	}
	if model != "" {
		args = append(args, "--model", model)
	}
	if effort := domain.EffectiveEffort(t.Effort, cfg.Effort); effort != "" {
		args = append(args, "--effort", string(effort))
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, err
	}
	args = append(args, extra...)
	return args, nil
}

func (Codec) Input(text string) any {
	return map[string]any{"event": "user", "message": map[string]string{"content": text}}
}

func (Codec) InputWithAttachments(text string, attachments []domain.Attachment) any {
	if len(attachments) == 0 {
		return (Codec{}).Input(text)
	}
	var notes []string
	for _, att := range attachments {
		p := strings.TrimSpace(att.Path)
		if p == "" {
			continue
		}
		name := strings.TrimSpace(att.Name)
		if name == "" {
			name = "image.png"
		}
		notes = append(notes, fmt.Sprintf("[Attached image %q is saved at: %s]", name, p))
	}
	body := strings.TrimSpace(text)
	if body == "" {
		body = "Please inspect the attached image(s)."
	}
	if len(notes) > 0 {
		body += "\n\n" + strings.Join(notes, "\n")
	}
	return (Codec{}).Input(body)
}

func (Codec) Decode(raw json.RawMessage) (streamjson.Event, error) {
	var m struct {
		Event          string
		ConversationID string `json:"conversation_id"`
		Init           struct{ Model string }
		Step           struct {
			ConversationID string `json:"conversation_id"`
			Type           string `json:"step_type"`
			Text           string `json:"text_delta"`
			Name           string `json:"tool_name"`
			Index          int    `json:"step_index"`
			State          string
			Tool           struct {
				Parameters, Output, Error json.RawMessage
			} `json:"tool_info"`
		} `json:"step_update"`
		Result struct {
			ConversationID            string `json:"conversation_id"`
			Status, Response, Message string
			Error                     json.RawMessage
			Usage                     struct {
				Input  int64 `json:"input_tokens"`
				Output int64 `json:"output_tokens"`
				Total  int64 `json:"total_tokens"`
			}
		}
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return streamjson.Event{}, fmt.Errorf("decode AGY stream-json: %w", err)
	}
	out := streamjson.Event{SessionID: m.ConversationID}
	switch m.Event {
	case "init":
		out.Model = m.Init.Model
	case "step_update":
		out.SessionID = m.Step.ConversationID
		id := "step-" + strconv.Itoa(m.Step.Index)
		switch m.Step.Type {
		case "agent_response":
			if m.Step.Text != "" {
				status := "inProgress"
				if m.Step.State == "DONE" {
					status = "completed"
				}
				out.Updates = []agent.Update{{ID: id, Kind: "assistant", Title: "AGY", Text: m.Step.Text, Status: status, Append: true}}
			}
		case "thinking", "thought":
			if m.Step.Text != "" {
				status := "inProgress"
				if m.Step.State == "DONE" {
					status = "completed"
				}
				out.Updates = []agent.Update{{ID: id, Kind: "reasoning", Title: "Thinking", Text: m.Step.Text, Status: status, Append: true}}
			}
		case "tool":
			status := "inProgress"
			if m.Step.State == "DONE" {
				status = "completed"
			}
			payload := strings.TrimSpace(string(m.Step.Tool.Parameters) + "\n" + string(m.Step.Tool.Output))
			if len(m.Step.Tool.Error) > 0 && string(m.Step.Tool.Error) != "null" {
				status, payload = "failed", payload+"\n"+string(m.Step.Tool.Error)
				errorText := strings.ToLower(string(m.Step.Tool.Error))
				out.Denied = strings.Contains(errorText, "permission") || strings.Contains(errorText, "approval")
			}
			out.Updates = []agent.Update{{ID: id, Kind: "tool", Title: m.Step.Name, Text: payload, Status: status}}
		}
	case "result":
		out.SessionID = m.Result.ConversationID
		state, detail := domain.Completed, ""
		if m.Result.Status != "SUCCESS" {
			state = domain.Failed
			detail = strings.TrimSpace(m.Result.Status + " " + m.Result.Message + " " + string(m.Result.Error))
		}
		if m.Result.Response != "" {
			out.Updates = append(out.Updates, agent.Update{ID: "agy-reply", Kind: "assistant", Title: "AGY", Text: m.Result.Response, Status: "completed"})
		}
		if m.Result.Usage.Total > 0 || m.Result.Usage.Output > 0 {
			out.Usage = &domain.UsageMetrics{
				InputTokens:  m.Result.Usage.Input,
				OutputTokens: m.Result.Usage.Output,
				TotalTokens:  m.Result.Usage.Total,
			}
			out.Updates = append(out.Updates, agent.Update{ID: "usage", Kind: "usage", Title: "Session tokens", Text: strconv.FormatInt(m.Result.Usage.Total, 10)})
		}
		result := agent.Result(state, detail)
		out.Result = &result
	}
	return out, nil
}

// ProbeModels executes `agy models` and parses the live model catalog.
// It streams stdout without waiting on leaked background child FDs and ensures
// a valid working directory (home dir) so the AGY CLI never hangs on `/`.
func (Codec) ProbeModels(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) []domain.ModelInfo {
	probeCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	args := append(append([]string(nil), resolved.PrefixArgs...), "models")
	cmd := exec.CommandContext(probeCtx, resolved.Path, args...)
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		cmd.Dir = home
	}
	cmd.Env = agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID", agent.ToolTokenEnv}, cfg.Env)
	cmd.Stderr = io.Discard

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil
	}
	if err := cmd.Start(); err != nil {
		return nil
	}

	var (
		mu       sync.Mutex
		buf      bytes.Buffer
		hasData  bool
		lastData time.Time
	)
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		tmp := make([]byte, 8192)
		for {
			n, rerr := stdout.Read(tmp)
			if n > 0 {
				mu.Lock()
				buf.Write(tmp[:n])
				hasData = true
				lastData = time.Now()
				mu.Unlock()
			}
			if rerr != nil {
				return
			}
		}
	}()

	waitDone := make(chan struct{})
	go func() {
		defer close(waitDone)
		_ = cmd.Wait()
	}()

	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	var eofTimer *time.Timer
	var eofC <-chan time.Time

	for {
		select {
		case <-waitDone:
			select {
			case <-readDone:
			case <-time.After(100 * time.Millisecond):
			}
			if eofTimer != nil {
				eofTimer.Stop()
			}
			mu.Lock()
			raw := buf.String()
			mu.Unlock()
			return ParseModelsOutput(raw)
		case <-readDone:
			readDone = nil
			eofTimer = time.NewTimer(50 * time.Millisecond)
			eofC = eofTimer.C
		case <-eofC:
			cancel()
			mu.Lock()
			raw := buf.String()
			mu.Unlock()
			return ParseModelsOutput(raw)
		case <-tick.C:
			mu.Lock()
			got := hasData
			idle := time.Since(lastData)
			raw := buf.String()
			mu.Unlock()
			if got && idle >= 500*time.Millisecond {
				if parsed := ParseModelsOutput(raw); len(parsed) > 0 {
					cancel()
					return parsed
				}
			}
		case <-probeCtx.Done():
			if eofTimer != nil {
				eofTimer.Stop()
			}
			mu.Lock()
			raw := buf.String()
			mu.Unlock()
			return ParseModelsOutput(raw)
		}
	}
}

type agyEffortSuffix struct {
	idSuffix   string
	nameSuffix string
	effort     domain.EffortLevel
}

var agyEffortSuffixes = []agyEffortSuffix{
	{idSuffix: "-xhigh", nameSuffix: " (XHigh)", effort: domain.EffortXHigh},
	{idSuffix: "-medium", nameSuffix: " (Medium)", effort: domain.EffortMedium},
	{idSuffix: "-high", nameSuffix: " (High)", effort: domain.EffortHigh},
	{idSuffix: "-low", nameSuffix: " (Low)", effort: domain.EffortLow},
	{idSuffix: "-max", nameSuffix: " (Max)", effort: domain.EffortMax},
}

var agyEffortOrder = []domain.EffortLevel{
	domain.EffortLow,
	domain.EffortMedium,
	domain.EffortHigh,
	domain.EffortXHigh,
	domain.EffortMax,
}

func matchAGYEffortVariant(id, name string) (baseID, baseName string, effort domain.EffortLevel, ok bool) {
	lowID := strings.ToLower(id)
	lowName := strings.ToLower(name)
	for _, sfx := range agyEffortSuffixes {
		if strings.HasSuffix(lowID, sfx.idSuffix) && strings.HasSuffix(lowName, strings.ToLower(sfx.nameSuffix)) {
			bID := strings.TrimSpace(id[:len(id)-len(sfx.idSuffix)])
			bName := strings.TrimSpace(name[:len(name)-len(sfx.nameSuffix)])
			if bID != "" && bName != "" {
				return bID, bName, sfx.effort, true
			}
		}
	}
	return "", "", domain.EffortDefault, false
}

func splitAGYModelLine(line string) (string, string, bool) {
	// Strip any carriage-return spinner prefix if present.
	if idx := strings.LastIndexByte(line, '\r'); idx >= 0 {
		line = line[idx+1:]
	}
	line = strings.TrimSpace(line)
	if line == "" {
		return "", "", false
	}
	var id, name string
	if left, right, ok := strings.Cut(line, "\t"); ok {
		id, name = strings.TrimSpace(left), strings.TrimSpace(right)
	} else if idx := strings.Index(line, "  "); idx > 0 {
		id, name = strings.TrimSpace(line[:idx]), strings.TrimSpace(line[idx:])
	} else {
		return "", "", false
	}
	if id == "" || name == "" || strings.ContainsAny(id, " \t") {
		return "", "", false
	}
	for _, r := range id {
		if r > 127 {
			return "", "", false
		}
	}
	return id, name, true
}

// ParseModelsOutput parses stdout from `agy models` (both TSV and aligned-space
// column formats) and collapses multi-effort variants such as
// `gemini-4-neon-{low,medium,high,xhigh}` into base models with `Efforts`.
func ParseModelsOutput(raw string) []domain.ModelInfo {
	type parsedRow struct {
		id, name         string
		baseID, baseName string
		effort           domain.EffortLevel
		hasEffort        bool
	}
	var rows []parsedRow
	baseCounts := make(map[string]int)
	for _, line := range strings.Split(raw, "\n") {
		id, name, ok := splitAGYModelLine(line)
		if !ok {
			continue
		}
		bID, bName, eff, hasEff := matchAGYEffortVariant(id, name)
		if hasEff {
			baseCounts[strings.ToLower(bID)]++
		}
		rows = append(rows, parsedRow{
			id:        id,
			name:      name,
			baseID:    bID,
			baseName:  bName,
			effort:    eff,
			hasEffort: hasEff,
		})
	}

	out := make([]domain.ModelInfo, 0, len(rows))
	idxByID := make(map[string]int, len(rows))
	for _, row := range rows {
		if row.hasEffort && baseCounts[strings.ToLower(row.baseID)] >= 2 {
			key := strings.ToLower(row.baseID)
			if idx, exists := idxByID[key]; exists {
				if !containsEffort(out[idx].Efforts, row.effort) {
					out[idx].Efforts = append(out[idx].Efforts, row.effort)
				}
				continue
			}
			idxByID[key] = len(out)
			out = append(out, domain.ModelInfo{
				ID:            row.baseID,
				Name:          row.baseName,
				Efforts:       []domain.EffortLevel{row.effort},
				DefaultEffort: row.effort,
			})
			continue
		}
		key := strings.ToLower(row.id)
		if _, exists := idxByID[key]; exists {
			continue
		}
		idxByID[key] = len(out)
		out = append(out, domain.ModelInfo{
			ID:   row.id,
			Name: row.name,
		})
	}

	for i := range out {
		if len(out[i].Efforts) > 1 {
			ordered := make([]domain.EffortLevel, 0, len(out[i].Efforts))
			for _, lvl := range agyEffortOrder {
				if containsEffort(out[i].Efforts, lvl) {
					ordered = append(ordered, lvl)
				}
			}
			out[i].Efforts = ordered
		}
	}
	if len(out) > 0 {
		out[0].IsDefault = true
	}
	return out
}

func containsEffort(list []domain.EffortLevel, target domain.EffortLevel) bool {
	for _, item := range list {
		if item == target {
			return true
		}
	}
	return false
}
