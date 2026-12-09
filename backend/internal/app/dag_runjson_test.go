package app

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/store"
	"kephal/internal/tern"
)

func readDAGRunJSONState(t *testing.T, snap store.DAGRunSnapshot) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(snap.Run.RunDir, "run.json"))
	if err != nil {
		t.Fatalf("read run.json: %v", err)
	}
	var doc dagRunBlackboardFile
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse run.json: %v", err)
	}
	return doc.State
}

// run.json must match the stored run state after every transition, not only
// terminal ones: a resumed run reads "running" there right away.
func TestDAGRunJSONFollowsResume(t *testing.T) {
	ctx, application := newDAGResumeTestApp(t)
	fail := true
	release := make(chan struct{})
	application.dag.setTestRunner(nodeRunnerFunc(func(_ context.Context, at nodeAttemptSpec) ([]string, string, []string, error) {
		if at.Node.ID == "n1" {
			return []string{"done"}, "build ok", nil, nil
		}
		if fail {
			return nil, "", nil, errors.New("IO error: Connection refused")
		}
		<-release
		return []string{"done"}, "review ok", nil, nil
	}))
	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: twoNodeResumeWorkflow(), Cwd: t.TempDir(), Goal: "g"})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	failed := waitDAGRunState(t, ctx, application, snap.Run.ID, tern.RunFailed)
	if got := readDAGRunJSONState(t, failed); got != string(tern.RunFailed) {
		t.Fatalf("run.json state = %s, want failed", got)
	}

	fail = false // the controller has exited; no runner is in flight
	resumed, err := application.dag.ResumeRun(ctx, snap.Run.ID, DAGResumeOptions{RetryFailed: true})
	if err != nil {
		t.Fatalf("ResumeRun: %v", err)
	}
	if got := readDAGRunJSONState(t, resumed); got != string(tern.RunRunning) {
		t.Fatalf("run.json state after resume = %s, want running", got)
	}
	close(release)
	done := waitDAGRunState(t, ctx, application, snap.Run.ID, tern.RunCompleted)
	if got := readDAGRunJSONState(t, done); got != string(tern.RunCompleted) {
		t.Fatalf("run.json state = %s, want completed", got)
	}
}
