package agy

import (
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

// TestLiveACPAgainstRealAGY drives the installed `agy` CLI end to end. It is skipped unless
// AKIVLI_LIVE_AGY=1 because it signs in, spends tokens and needs network access.
func TestLiveACPAgainstRealAGY(t *testing.T) {
	if os.Getenv("AKIVLI_LIVE_AGY") != "1" {
		t.Skip("set AKIVLI_LIVE_AGY=1 to run against the installed agy CLI")
	}
	dir := t.TempDir()

	// A conversation created by the legacy print-mode transport must resume over ACP, so
	// existing Akivili threads keep their AGY history after the transport switch.
	cmd := exec.Command("agy", "-p", "Remember the codeword PLUM. Reply with just OK.", "--output-format", "stream-json", "--model", "gemini-3.8-flash")
	cmd.Dir = dir
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("print-mode agy: %v\n%s", err, out)
	}
	var legacyID string
	for _, line := range strings.Split(string(out), "\n") {
		var m struct {
			ConversationID string `json:"conversation_id"`
		}
		if json.Unmarshal([]byte(line), &m) == nil && m.ConversationID != "" {
			legacyID = m.ConversationID
			break
		}
	}
	if legacyID == "" {
		t.Fatalf("no conversation id in print-mode output:\n%s", out)
	}

	a := NewACPAdapter("")
	defer a.Close()
	run := func(thread domain.Thread, input string) (map[string]agent.Update, agent.Outcome) {
		sink := newRecordingSink()
		spec := agent.Spec{Thread: thread, Run: domain.Run{Input: input}}
		outcome := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
		order, byID := sink.entries()
		for _, id := range order {
			u := byID[id]
			t.Logf("%-28s %-10s %-11s %q", id, u.Kind, u.Status, agent.SafeText(u.Text, 160))
		}
		return byID, outcome
	}
	has := func(byID map[string]agent.Update, kind, substr string) bool {
		for _, u := range byID {
			if u.Kind == kind && strings.TrimSpace(u.Text) != "" && strings.Contains(strings.ToUpper(u.Text), strings.ToUpper(substr)) {
				return true
			}
		}
		return false
	}

	// 1. A fresh ACP session streams the model's reasoning text.
	byID, outcome := run(domain.Thread{ID: "live-new", Worktree: t.TempDir(), Model: "gemini-4-neon", Effort: domain.EffortHigh, PermissionMode: domain.ModeAuto},
		"Is 391 prime? Reason it through, then answer in one short sentence. Do not use tools.")
	if outcome.State != domain.Completed || !has(byID, "reasoning", "") || !has(byID, "assistant", "") {
		t.Fatalf("fresh session: outcome=%+v reasoning=%v", outcome, has(byID, "reasoning", ""))
	}

	// 2. The legacy print-mode conversation resumes with its history and runs tools.
	byID, outcome = run(domain.Thread{ID: "live-legacy", Worktree: dir, ProviderID: legacyID, Model: "gemini-4-neon", Effort: domain.EffortLow, PermissionMode: domain.ModeFullAccess},
		"What was the codeword? Run the shell command `echo live-ok` first, then answer with the codeword only.")
	if outcome.State != domain.Completed || !has(byID, "assistant", "PLUM") {
		t.Fatalf("legacy resume: outcome=%+v", outcome)
	}
	sawToolOut := false
	for _, u := range byID {
		if u.Kind == "tool" {
			if u.Status == "inProgress" {
				t.Fatalf("tool left running after the turn: %+v", u)
			}
			if _, rest, ok := strings.Cut(u.Text, "\n"); ok && strings.Contains(rest, "live-ok") {
				sawToolOut = true
			}
		}
	}
	if !sawToolOut {
		t.Fatalf("expected completed tool output containing live-ok, got %+v", byID)
	}
}
