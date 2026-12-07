package app

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"

	agent "kephal/internal/runtime"
	"kephal/internal/tern"
)

const claudeOAuthExpired = "Failed to authenticate. OAuth session expired and could not be refreshed"

// An agent node that lost its login parks the run as interrupted (not
// failed); --retry-interrupted re-runs only that node, and run.json follows
// every state change, including the resume.
func TestDAGAuthExpiredInterruptsRunAndResumes(t *testing.T) {
	if !agent.IsAuthOrVerificationError(claudeOAuthExpired) {
		t.Fatalf("Claude OAuth expiry must classify as an auth error")
	}
	ctx, application := newDAGResumeTestApp(t)
	var (
		mu       sync.Mutex
		calls    = map[string]int{}
		loggedIn bool
	)
	release := make(chan struct{})
	application.dag.setTestRunner(nodeRunnerFunc(func(_ context.Context, at nodeAttemptSpec) ([]string, string, []string, error) {
		mu.Lock()
		calls[at.Node.ID]++
		ok := loggedIn
		mu.Unlock()
		if at.Node.ID == "n1" {
			return []string{"done"}, "build ok", nil, nil
		}
		if !ok {
			return nil, claudeOAuthExpired, nil, dagNodeAuthError{Err: errors.New(claudeOAuthExpired)}
		}
		<-release
		return []string{"done"}, "review ok", nil, nil
	}))

	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: twoNodeResumeWorkflow(), Cwd: t.TempDir(), Goal: "g"})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	runID := snap.Run.ID
	parked := waitDAGRunState(t, ctx, application, runID, tern.RunInterrupted)
	if !strings.HasPrefix(parked.Run.Error, "auth_expired:") || !strings.Contains(parked.Run.Error, "--retry-interrupted") {
		t.Fatalf("run error = %q, want auth_expired with the resume hint", parked.Run.Error)
	}
	if parked.Run.EndedAt != nil {
		t.Fatalf("interrupted run must stay open, ended_at=%v", *parked.Run.EndedAt)
	}
	if got := dagNodeState(parked, "n2").State; got != string(tern.NodeInterrupted) {
		t.Fatalf("n2 state = %s, want interrupted", got)
	}
	for _, att := range parked.Attempts {
		if att.State == string(tern.NodeRunning) {
			t.Fatalf("attempt %s#%d left running", att.NodeID, att.Attempt)
		}
	}
	if got := readDAGRunJSONState(t, parked); got != string(tern.RunInterrupted) {
		t.Fatalf("run.json state = %s, want interrupted", got)
	}

	mu.Lock()
	loggedIn = true
	mu.Unlock()
	resumed, err := application.dag.ResumeRun(ctx, runID, DAGResumeOptions{RetryInterrupted: true})
	if err != nil {
		t.Fatalf("ResumeRun: %v", err)
	}
	if got := readDAGRunJSONState(t, resumed); got != string(tern.RunRunning) {
		t.Fatalf("run.json state after resume = %s, want running", got)
	}
	close(release)
	done := waitDAGRunState(t, ctx, application, runID, tern.RunCompleted)
	if got := readDAGRunJSONState(t, done); got != string(tern.RunCompleted) {
		t.Fatalf("run.json state = %s, want completed", got)
	}
	mu.Lock()
	defer mu.Unlock()
	if calls["n1"] != 1 || calls["n2"] != 2 {
		t.Fatalf("calls = %v, want n1 once and n2 twice", calls)
	}
}
