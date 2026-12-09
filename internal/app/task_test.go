package app

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

type scriptedRuntime struct {
	reviewer bool
}

func (scriptedRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (a scriptedRuntime) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	if err := sink.Bound("test-"+spec.Thread.ID, "fixture"); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	if err := sink.Started("test-turn-" + spec.Run.ID); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	if a.reviewer {
		if spec.Thread.Role != "reviewer" || !strings.Contains(spec.Run.Input, "fixed contract") ||
			!strings.Contains(spec.Run.Input, "Verification") {
			return agent.Result(domain.Failed, "reviewer did not receive frozen evidence")
		}
		response := agent.Result(domain.Completed, "")
		response.Structured = json.RawMessage(`{"decision":"accepted","findings":[]}`)
		return response
	}
	if spec.Thread.TaskID != "" {
		if err := os.WriteFile(filepath.Join(spec.Thread.Worktree, "fixture.txt"), []byte("integration ready\n"), 0600); err != nil {
			return agent.Result(domain.Failed, err.Error())
		}
	}
	_ = sink.Update(agent.Update{ID: "reply", Kind: "assistant", Text: "fixture result"})
	return agent.Result(domain.Completed, "")
}

func createGitProject(t *testing.T, root, name string) string {
	t.Helper()
	dir := filepath.Join(root, name)
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "fixture.txt"), []byte("baseline\n"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"init", "-b", "main"},
		{"add", "fixture.txt"},
		{"-c", "user.name=kephal fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "baseline"},
	} {
		c := exec.Command("git", args...)
		c.Dir = dir
		if out, err := c.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v (%s)", args, err, out)
		}
	}
	return dir
}

func TestHandoffVerificationReviewAndWake(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("Git is required")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
	defer cancel()
	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": scriptedRuntime{}, "claude": scriptedRuntime{reviewer: true},
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()
	perform := func(method, key string, in, out any) {
		t.Helper()
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: key, Params: b})
		if err != nil {
			t.Fatalf("%s: %v", method, err)
		}
		if out != nil {
			b, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(b, out); err != nil {
				t.Fatal(err)
			}
		}
	}
	front, back := createGitProject(t, root, "front end"), createGitProject(t, root, "back end")
	var from, to domain.Thread
	for _, project := range []struct {
		dir, key string
		thread   *domain.Thread
	}{{front, "front", &from}, {back, "back", &to}} {
		var p domain.Project
		perform("project.import", "import-"+project.key, ProjectParams{Path: project.dir}, &p)
		perform("thread.create", "session-"+project.key, CreateParams{ProjectID: p.ID}, project.thread)
	}
	check := "grep -qx 'integration ready' fixture.txt"
	if runtime.GOOS == "windows" {
		check = "if ((Get-Content -LiteralPath fixture.txt -Raw).Trim() -ne 'integration ready') { exit 1 }"
	}
	var task domain.Task
	request := DelegateParams{SourceThreadID: from.ID, TargetThreadID: to.ID, Title: "Integration",
		Request: "Complete the fixture", Contract: "fixed contract", Check: check, WakeSource: true, Review: true}
	perform("task.delegate", "delegate-fixture", request, &task)
	var duplicate domain.Task
	perform("task.delegate", "delegate-fixture", request, &duplicate)
	if duplicate.ID != task.ID || duplicate.WorkerThreadID != task.WorkerThreadID {
		t.Fatal("duplicate task was allocated")
	}
	for {
		task, err = db.Task(task.ID)
		if err != nil {
			t.Fatal(err)
		}
		if task.State == domain.TaskReady {
			break
		}
		if task.State == domain.TaskBlocked || task.State == domain.TaskReconcile || ctx.Err() != nil {
			t.Fatalf("handoff did not become ready: %+v", task)
		}
		time.Sleep(35 * time.Millisecond)
	}
	if task.EvidenceID == "" || task.SnapshotID == "" || task.ReviewID == "" {
		t.Fatalf("handoff is missing evidence: %+v", task)
	}
	perform("task.accept", "accept-fixture", TaskParams{ID: task.ID}, &task)
	if task.State != domain.TaskAccepted {
		t.Fatalf("handoff did not accept: %+v", task)
	}
	source, err := db.Snapshot(ctx, from.ID)
	if err != nil {
		t.Fatal(err)
	}
	var messages, wakes int
	for _, entry := range source.Timeline {
		if entry.Status == "task_result" {
			messages++
		}
		if entry.Kind == "input" && strings.Contains(entry.Text, "A handoff you requested") {
			wakes++
		}
	}
	if messages != 1 || wakes != 1 {
		t.Fatalf("handoff returned messages=%d wakes=%d", messages, wakes)
	}
	contents, err := os.ReadFile(filepath.Join(back, "fixture.txt"))
	if err != nil || strings.TrimSpace(string(contents)) != "baseline" {
		t.Fatal("handoff modified the original target project")
	}
}
