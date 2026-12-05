package app

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func initSharedGitRepo(t *testing.T, dir string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
		}
	}
	runGit("init", "-b", "main")
	runGit("config", "user.name", "Test")
	runGit("config", "user.email", "test@example.com")
	writeRepoFile(t, dir, "README.md", "line1\nline2\n")
	writeRepoFile(t, dir, "internal/ui/settings.go", "package ui\n\nfunc Settings() {}\n")
	runGit("add", "-A")
	runGit("commit", "-m", "initial")
}

func writeRepoFile(t *testing.T, dir, rel, content string) {
	t.Helper()
	full := filepath.Join(dir, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

type scriptedTurnRuntime struct {
	mu       sync.Mutex
	handlers map[string]func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome
}

func newScriptedTurnRuntime() *scriptedTurnRuntime {
	return &scriptedTurnRuntime{
		handlers: make(map[string]func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome),
	}
}

func (r *scriptedTurnRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r *scriptedTurnRuntime) OnThread(threadID string, fn func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome) {
	r.mu.Lock()
	r.handlers[threadID] = fn
	r.mu.Unlock()
}

func (r *scriptedTurnRuntime) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	_ = sink.Bound("sess-"+spec.Thread.ID, "test-model")
	_ = sink.Started("turn-" + spec.Run.ID)
	r.mu.Lock()
	fn := r.handlers[spec.Thread.ID]
	r.mu.Unlock()
	if fn != nil {
		return fn(ctx, spec, sink)
	}
	_ = sink.Update(agent.Update{ID: "reply", Kind: "assistant", Text: "ok", Status: "completed"})
	return agent.Result(domain.Completed, "")
}

func waitRunFinished(t *testing.T, db *store.Store, runID string) domain.Run {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		r, err := db.Run(runID)
		if err == nil && (r.State == domain.Completed || r.State == domain.Failed || r.State == domain.Interrupted || r.State == domain.Cancelled) {
			return r
		}
		time.Sleep(20 * time.Millisecond)
	}
	r, _ := db.Run(runID)
	t.Fatalf("timed out waiting for run %s to finish (state=%s)", runID, r.State)
	return r
}

func turnChangesForRun(t *testing.T, db *store.Store, threadID, runID string) (domain.TurnChanges, bool, string) {
	t.Helper()
	entries, err := db.ThreadTimeline(threadID)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if e.RunID == runID && e.Kind == "changes" {
			tc, ok := domain.ParseTurnChanges(e.Text)
			return tc, ok, e.Text
		}
	}
	return domain.TurnChanges{}, false, ""
}

func TestSharedWorkspaceTurnChangesAttribution(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	root := t.TempDir()
	repoDir := filepath.Join(root, "akivili-repo")
	initSharedGitRepo(t, repoDir)

	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	rt := newScriptedTurnRuntime()
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"agy":    rt,
		"claude": rt,
		"codex":  rt,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) error {
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(raw, out); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	}

	var proj domain.Project
	if err := call("project.import", "imp-attr-1", ProjectParams{Path: repoDir}, &proj); err != nil {
		t.Fatal(err)
	}
	var tA, tB domain.Thread
	if err := call("thread.create", "thr-attr-a", CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "Browser Sidecar"}, &tA); err != nil {
		t.Fatal(err)
	}
	if err := call("thread.create", "thr-attr-b", CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "ReadOnly Plan"}, &tB); err != nil {
		t.Fatal(err)
	}

	// -------------------------------------------------------------------------
	// Scenario 1 (Screenshot repro):
	// Session A creates 12 files under sidecar/browser-engine/ while Session B
	// runs a read-only planning turn. Session B finishes BEFORE Session A, AND
	// then Scenario 2 verifies Session B finishing AFTER Session A released claims.
	// -------------------------------------------------------------------------
	bStarted := make(chan struct{})
	aWroteFiles := make(chan struct{})
	bFinished := make(chan struct{})

	rt.OnThread(tA.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		// Session A claims sidecar/browser-engine and writes 12 files after Session B started.
		var claimRes ClaimFilesResult
		_ = call("tool.session_claim_files", "", ToolParams{
			Token: spec.Tools.Token,
			Paths: []string{"sidecar/browser-engine"},
			Note:  "build browser sidecar",
		}, &claimRes)
		<-bStarted
		for i := 1; i <= 12; i++ {
			rel := fmt.Sprintf("sidecar/browser-engine/file_%02d.ts", i)
			abs := filepath.Join(repoDir, filepath.FromSlash(rel))
			writeRepoFile(t, repoDir, rel, fmt.Sprintf("export const f%d = %d;\nexport const extra%d = true;\n", i, i, i))
			rawIn, _ := json.Marshal(map[string]any{"Path": abs, "Content": "export const x = 1;\n"})
			_ = sink.Update(agent.Update{
				ID:     fmt.Sprintf("w-%02d", i),
				Kind:   "tool",
				Title:  "write_file",
				Text:   string(rawIn),
				Status: "completed",
			})
		}
		close(aWroteFiles)
		<-bFinished
		_ = sink.Update(agent.Update{ID: "reply-a", Kind: "assistant", Text: "Created 12 sidecar files.", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})

	rt.OnThread(tB.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		close(bStarted)
		// Session B only does read-only analysis (read_file, git status, research subagent).
		_ = sink.Update(agent.Update{ID: "r1", Kind: "tool", Title: "read_file", Text: `{"Path":"README.md"}`, Status: "completed"})
		_ = sink.Update(agent.Update{ID: "c1", Kind: "tool", Title: "run_command", Text: `{"CommandLine":"git status; git diff --stat"}`, Status: "completed"})
		_ = sink.Update(agent.Update{ID: "s1", Kind: "tool", Title: "invoke_subagent", Text: `{"TypeName":"research","Role":"Explorer","Prompt":"inspect"}`, Status: "completed"})
		<-aWroteFiles
		_ = sink.Update(agent.Update{ID: "reply-b", Kind: "assistant", Text: "如果要开始做第一期，告诉我即可推进。", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})

	var rA1, rB1 domain.Run
	if err := call("run.send", "send-a-1", TextParams{ThreadID: tA.ID, Text: "create sidecar"}, &rA1); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-b-1", TextParams{ThreadID: tB.ID, Text: "plan phase 1"}, &rB1); err != nil {
		t.Fatal(err)
	}

	waitRunFinished(t, db, rB1.ID)
	close(bFinished)
	waitRunFinished(t, db, rA1.ID)

	if tcB, hasB, rawB := turnChangesForRun(t, db, tB.ID, rB1.ID); hasB || rawB != "" {
		t.Fatalf("read-only Session B must NOT inherit Session A's sidecar files, got has=%v tc=%+v raw=%q", hasB, tcB, rawB)
	}
	tcA, hasA, _ := turnChangesForRun(t, db, tA.ID, rA1.ID)
	if !hasA || len(tcA.Files) != 12 || tcA.Added != 24 {
		t.Fatalf("expected Session A to own all 12 sidecar files (+24), got has=%v tc=%+v", hasA, tcA)
	}

	// -------------------------------------------------------------------------
	// Scenario 2:
	// Both sessions edit DIFFERENT files concurrently; Session A finishes and
	// releases its claims BEFORE Session B finishes; Session B also runs a
	// mutating shell command creating its own file `generated/b.txt`.
	// -------------------------------------------------------------------------
	b2Started := make(chan struct{})
	a2Done := make(chan struct{})

	rt.OnThread(tA.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		var claimRes ClaimFilesResult
		_ = call("tool.session_claim_files", "", ToolParams{
			Token: spec.Tools.Token,
			Paths: []string{"sidecar/browser-engine"},
		}, &claimRes)
		<-b2Started
		writeRepoFile(t, repoDir, "sidecar/browser-engine/extra.ts", "export const extra = 42;\n")
		// Even if Session A created extra.ts via shell without write_file, its claim + attribution protects it.
		_ = sink.Update(agent.Update{ID: "sh-a2", Kind: "tool", Title: "run_command", Text: `{"CommandLine":"node gen_sidecar.js"}`, Status: "completed"})
		_ = sink.Update(agent.Update{ID: "reply-a2", Kind: "assistant", Text: "updated sidecar", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})

	rt.OnThread(tB.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		close(b2Started)
		// Wait until Session A has ALREADY finished and released its live claims!
		<-a2Done
		writeRepoFile(t, repoDir, "internal/ui/settings.go", "package ui\n\nfunc Settings() {\n\tprintln(1)\n}\n")
		rawEdit, _ := json.Marshal(map[string]any{
			"Path": filepath.Join(repoDir, "internal", "ui", "settings.go"),
		})
		_ = sink.Update(agent.Update{ID: "ed-b2", Kind: "tool", Title: "edit_file", Text: string(rawEdit), Status: "completed"})
		// Session B also runs a mutating shell command creating generated/b.txt.
		writeRepoFile(t, repoDir, "generated/b.txt", "gen line 1\ngen line 2\n")
		_ = sink.Update(agent.Update{ID: "sh-b2", Kind: "tool", Title: "run_command", Text: `{"CommandLine":"python make_b.py"}`, Status: "completed"})
		_ = sink.Update(agent.Update{ID: "reply-b2", Kind: "assistant", Text: "updated settings and b.txt", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})

	var rA2, rB2 domain.Run
	if err := call("run.send", "send-a-2", TextParams{ThreadID: tA.ID, Text: "add extra.ts"}, &rA2); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-b-2", TextParams{ThreadID: tB.ID, Text: "edit settings"}, &rB2); err != nil {
		t.Fatal(err)
	}

	waitRunFinished(t, db, rA2.ID)
	close(a2Done)
	waitRunFinished(t, db, rB2.ID)

	tcA2, hasA2, _ := turnChangesForRun(t, db, tA.ID, rA2.ID)
	if !hasA2 || len(tcA2.Files) != 1 || tcA2.Files[0].Path != "sidecar/browser-engine/extra.ts" {
		t.Fatalf("expected Session A turn 2 to own ONLY sidecar/browser-engine/extra.ts, got has=%v tc=%+v", hasA2, tcA2)
	}
	tcB2, hasB2, _ := turnChangesForRun(t, db, tB.ID, rB2.ID)
	if !hasB2 {
		t.Fatalf("expected Session B turn 2 to have TurnChanges, got none")
	}
	gotB2 := make([]string, 0, len(tcB2.Files))
	for _, f := range tcB2.Files {
		gotB2 = append(gotB2, f.Path)
	}
	wantB2 := []string{"generated/b.txt", "internal/ui/settings.go"}
	if !slices.Equal(gotB2, wantB2) {
		t.Fatalf("expected Session B turn 2 to own %v (excluding Session A's released-claim extra.ts), got %v", wantB2, gotB2)
	}

	// -------------------------------------------------------------------------
	// Scenario 3:
	// Session A starts SOLO (never calls session_claim_files), creates a file via
	// write_file; Session B overlaps, edits README.md + runs `go test ./...`.
	// Even without claims, neither session contaminates the other!
	// -------------------------------------------------------------------------
	b3Started := make(chan struct{})
	bothEdited := make(chan struct{})
	var wg3 sync.WaitGroup
	wg3.Add(2)

	rt.OnThread(tA.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		<-b3Started
		writeRepoFile(t, repoDir, "sidecar/browser-engine/unclaimed.ts", "export const u = 1;\n")
		_ = sink.Update(agent.Update{
			ID:     "w-unclaimed",
			Kind:   "tool",
			Title:  "File changes",
			Text:   "sidecar/browser-engine/unclaimed.ts\n+export const u = 1;\n",
			Status: "completed",
		})
		wg3.Done()
		<-bothEdited
		_ = sink.Update(agent.Update{ID: "reply-a3", Kind: "assistant", Text: "done a3", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})

	rt.OnThread(tB.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		close(b3Started)
		writeRepoFile(t, repoDir, "README.md", "line1\nline2\nline3\n")
		_ = sink.Update(agent.Update{
			ID:     "e-readme",
			Kind:   "tool",
			Title:  "Edit",
			Text:   `{"file_path":"README.md","old_string":"line2\n","new_string":"line2\nline3\n"}`,
			Status: "completed",
		})
		// Simulate Claude's streaming Bash (`go test ./...`) including non-JSON tool_result.
		_ = sink.Update(agent.Update{ID: "t-bash", Kind: "tool", Title: "Bash", Text: "", Status: "inProgress"})
		_ = sink.Update(agent.Update{ID: "t-bash", Kind: "tool", Title: "Bash", Text: `{"command":"go test ./..."}`, Status: "inProgress"})
		_ = sink.Update(agent.Update{ID: "t-bash", Kind: "tool", Title: "", Text: "ok kephal/internal/app 0.2s", Status: "completed"})
		wg3.Done()
		<-bothEdited
		_ = sink.Update(agent.Update{ID: "reply-b3", Kind: "assistant", Text: "done b3", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})

	var rA3, rB3 domain.Run
	if err := call("run.send", "send-a-3", TextParams{ThreadID: tA.ID, Text: "write unclaimed"}, &rA3); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-b-3", TextParams{ThreadID: tB.ID, Text: "edit readme"}, &rB3); err != nil {
		t.Fatal(err)
	}
	wg3.Wait()
	close(bothEdited)
	waitRunFinished(t, db, rA3.ID)
	waitRunFinished(t, db, rB3.ID)

	tcA3, hasA3, _ := turnChangesForRun(t, db, tA.ID, rA3.ID)
	if !hasA3 || len(tcA3.Files) != 1 || tcA3.Files[0].Path != "sidecar/browser-engine/unclaimed.ts" {
		t.Fatalf("expected Session A turn 3 to own ONLY unclaimed.ts, got has=%v tc=%+v", hasA3, tcA3)
	}
	tcB3, hasB3, _ := turnChangesForRun(t, db, tB.ID, rB3.ID)
	if !hasB3 || len(tcB3.Files) != 1 || tcB3.Files[0].Path != "README.md" || tcB3.Added != 1 || tcB3.Removed != 0 {
		t.Fatalf("expected Session B turn 3 to own ONLY README.md (+1 -0), got has=%v tc=%+v", hasB3, tcB3)
	}

	// -------------------------------------------------------------------------
	// Scenario 4:
	// Reverted edit in a Git-backed turn emits authoritative empty `{"files":[]}`
	// so the UI won't resurrect a stale edit tool fallback card.
	// -------------------------------------------------------------------------
	rt.OnThread(tB.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		_ = sink.Update(agent.Update{
			ID:     "e-rev",
			Kind:   "tool",
			Title:  "edit_file",
			Text:   `{"Path":"README.md","Target":"line3","Replacement":"temp"}`,
			Status: "completed",
		})
		// File content unchanged on disk (net 0 diff).
		_ = sink.Update(agent.Update{ID: "reply-b4", Kind: "assistant", Text: "reverted", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})
	var rB4 domain.Run
	if err := call("run.send", "send-b-4", TextParams{ThreadID: tB.ID, Text: "revert"}, &rB4); err != nil {
		t.Fatal(err)
	}
	waitRunFinished(t, db, rB4.ID)
	_, hasFiles4, raw4 := turnChangesForRun(t, db, tB.ID, rB4.ID)
	if hasFiles4 || raw4 != `{"files":[]}` {
		t.Fatalf("expected authoritative empty marker {\"files\":[]} for reverted edit, got hasFiles=%v raw=%q", hasFiles4, raw4)
	}

	// -------------------------------------------------------------------------
	// Scenario 5:
	// Solo read-only turn (plus writing an AGY artifact OUTSIDE the repository)
	// while an external terminal/editor adds untracked files must NOT attribute
	// external repo files to this turn.
	// -------------------------------------------------------------------------
	extArtifact := filepath.Join(root, "appdata", "brain", "implementation_plan.md")
	rt.OnThread(tB.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		writeRepoFile(t, repoDir, "external_ide_scratch.txt", "created by external IDE\n")
		_ = sink.Update(agent.Update{ID: "ro-1", Kind: "tool", Title: "Read", Text: `{"file_path":"README.md"}`, Status: "completed"})
		rawExt, _ := json.Marshal(map[string]any{"Path": extArtifact, "Content": "# Phase 1 Plan\n"})
		_ = sink.Update(agent.Update{ID: "ext-art-1", Kind: "tool", Title: "write_file", Text: string(rawExt), Status: "completed"})
		_ = sink.Update(agent.Update{ID: "reply-b5", Kind: "assistant", Text: "explained README and wrote external plan artifact", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})
	var rB5 domain.Run
	if err := call("run.send", "send-b-5", TextParams{ThreadID: tB.ID, Text: "explain README"}, &rB5); err != nil {
		t.Fatal(err)
	}
	waitRunFinished(t, db, rB5.ID)
	if tcB5, hasB5, rawB5 := turnChangesForRun(t, db, tB.ID, rB5.ID); hasB5 || rawB5 != "" {
		t.Fatalf("read-only + external-artifact turn must NOT inherit external repo file, got has=%v tc=%+v raw=%q", hasB5, tcB5, rawB5)
	}

	// -------------------------------------------------------------------------
	// Scenario 6:
	// Session A commits a new file via `git commit` while Session B is running a
	// read-only turn in the same shared workspace. Session B must still see 0 changes.
	// -------------------------------------------------------------------------
	b6Started := make(chan struct{})
	a6Committed := make(chan struct{})
	b6Done := make(chan struct{})
	rt.OnThread(tA.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		<-b6Started
		writeRepoFile(t, repoDir, "sidecar/browser-engine/committed.ts", "export const committed = true;\n")
		_ = sink.Update(agent.Update{ID: "w-c6", Kind: "tool", Title: "write_file", Text: `{"Path":"sidecar/browser-engine/committed.ts"}`, Status: "completed"})
		_ = sink.Update(agent.Update{ID: "sh-c6", Kind: "tool", Title: "run_command", Text: `{"CommandLine":"git add sidecar/browser-engine/committed.ts && git commit -m add"}`, Status: "completed"})
		cmdAdd := exec.Command("git", "-C", repoDir, "add", "sidecar/browser-engine/committed.ts")
		if out, err := cmdAdd.CombinedOutput(); err != nil {
			t.Errorf("git add failed: %v\n%s", err, string(out))
		}
		cmdCommit := exec.Command("git", "-C", repoDir, "commit", "-m", "feat: add committed sidecar file")
		if out, err := cmdCommit.CombinedOutput(); err != nil {
			t.Errorf("git commit failed: %v\n%s", err, string(out))
		}
		close(a6Committed)
		<-b6Done
		_ = sink.Update(agent.Update{ID: "reply-a6", Kind: "assistant", Text: "committed", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})
	rt.OnThread(tB.ID, func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
		close(b6Started)
		_ = sink.Update(agent.Update{ID: "ro-6", Kind: "tool", Title: "read_file", Text: `{"Path":"README.md"}`, Status: "completed"})
		<-a6Committed
		_ = sink.Update(agent.Update{ID: "reply-b6", Kind: "assistant", Text: "read only ok", Status: "completed"})
		return agent.Result(domain.Completed, "")
	})
	var rA6, rB6 domain.Run
	if err := call("run.send", "send-a-6", TextParams{ThreadID: tA.ID, Text: "commit sidecar"}, &rA6); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-b-6", TextParams{ThreadID: tB.ID, Text: "read readme"}, &rB6); err != nil {
		t.Fatal(err)
	}
	waitRunFinished(t, db, rB6.ID)
	close(b6Done)
	waitRunFinished(t, db, rA6.ID)
	if tcB6, hasB6, rawB6 := turnChangesForRun(t, db, tB.ID, rB6.ID); hasB6 || rawB6 != "" {
		t.Fatalf("read-only Session B must NOT inherit Session A's git commit, got has=%v tc=%+v raw=%q", hasB6, tcB6, rawB6)
	}
	tcA6, hasA6, _ := turnChangesForRun(t, db, tA.ID, rA6.ID)
	if !hasA6 || len(tcA6.Files) != 1 || tcA6.Files[0].Path != "sidecar/browser-engine/committed.ts" {
		t.Fatalf("expected Session A turn 6 to own committed.ts, got has=%v tc=%+v", hasA6, tcA6)
	}
}

func TestClassifyShellCommandForAttribution(t *testing.T) {
	cases := []struct {
		cmd  string
		want observedToolClass
	}{
		// Read-only commands (POSIX & PowerShell & git & gh)
		{`git status`, toolClassReadOnly},
		{`git status; Get-ChildItem -Name`, toolClassReadOnly},
		{`git diff --stat HEAD -- internal/`, toolClassReadOnly},
		{`git log -n 10 --oneline 2>&1`, toolClassReadOnly},
		{`rg "TurnChanges" internal/ 2>/dev/null | head -n 20`, toolClassReadOnly},
		{`powershell -NoProfile -Command "[Console]::OutputEncoding = [Text.Encoding]::UTF8; git status; Get-Content README.md"`, toolClassReadOnly},
		{`git branch -a`, toolClassReadOnly},
		{`git stash list`, toolClassReadOnly},
		{`gh pr view 42`, toolClassReadOnly},
		{`gofmt -l internal/`, toolClassReadOnly},
		{`sed -n '1,40p' internal/app/app.go`, toolClassReadOnly},
		{`find internal -name '*.go'`, toolClassReadOnly},

		// Pure verify commands
		{`go test ./...`, toolClassVerify},
		{`CGO_ENABLED=0 go test ./internal/app/... -run TestFoo`, toolClassVerify},
		{`go vet ./... && go build ./...`, toolClassVerify},
		{`npx tsc --noEmit`, toolClassVerify},
		{`python -m pytest tests/`, toolClassVerify},
		{`cargo clippy`, toolClassVerify},

		// Mutating commands
		{`echo "hello" > new.txt`, toolClassMutating},
		{`git status > status.txt`, toolClassMutating},
		{`Get-Content a.txt | Set-Content b.txt`, toolClassMutating},
		{`sed -i 's/a/b/g' foo.go`, toolClassMutating},
		{`find . -name '*.tmp' -delete`, toolClassMutating},
		{`gofmt -w internal/`, toolClassMutating},
		{`go test -update ./...`, toolClassMutating},
		{`go build -o bin/kephal ./cmd/kephal`, toolClassMutating},
		{`go build ./cmd/kephal`, toolClassMutating},
		{`go mod tidy`, toolClassMutating},
		{`git commit -m "feat"`, toolClassMutating},
		{`git diff --output=changes.patch`, toolClassMutating},
		{`yq -i '.a = 1' config.yaml`, toolClassMutating},
		{`git branch new-feature`, toolClassMutating},
		{`git stash`, toolClassMutating},
		{`tsc`, toolClassMutating},
		{`eslint --fix src/`, toolClassMutating},
		{`python gen_files.py`, toolClassMutating},
		{`rm -rf sidecar/tmp`, toolClassMutating},
		{`echo $(touch evil.txt)`, toolClassMutating},
	}

	for _, tc := range cases {
		got := classifyShellCommandForAttribution(tc.cmd)
		if got != tc.want {
			t.Errorf("classifyShellCommandForAttribution(%q) = %v, want %v", tc.cmd, got, tc.want)
		}
	}
}

func TestObserveUpdateStreamingPreservesClassificationAndExtractsPatchPaths(t *testing.T) {
	tr := newTurnAttributionTracker()
	wt := filepath.FromSlash("/repo/project")
	tr.BeginRun(wt, "t1", "r1", nil)

	// 1. Claude Bash streaming: empty start -> JSON read-only command -> plain-text tool_result.
	tr.ObserveUpdate("r1", agent.Update{ID: "b1", Kind: "tool", Title: "Bash", Status: "inProgress"})
	tr.ObserveUpdate("r1", agent.Update{ID: "b1", Kind: "tool", Title: "Bash", Text: `{"command":"git status"}`, Status: "inProgress"})
	tr.ObserveUpdate("r1", agent.Update{ID: "b1", Kind: "tool", Title: "", Text: "On branch main\nChanges not staged", Status: "completed"})

	// 2. Claude Agent(Explore) streaming -> plain-text tool_result.
	tr.ObserveUpdate("r1", agent.Update{ID: "a1", Kind: "tool", Title: "Agent", Text: `{"subagent_type":"Explore","prompt":"find files"}`, Status: "inProgress"})
	tr.ObserveUpdate("r1", agent.Update{ID: "a1", Kind: "tool", Title: "", Text: "Found 3 matching files.", Status: "completed"})

	// 3. AGY workspace MCP call_mcp_tool -> read-only.
	tr.ObserveUpdate("r1", agent.Update{ID: "m1", Kind: "tool", Title: "call_mcp_tool", Text: `{"ServerName":"kephal","ToolName":"thread_list","Arguments":{}}`, Status: "completed"})

	// Should still be strictly read-only -> filters out all concurrent diffs.
	raw := domain.TurnChanges{
		Added: 50,
		Files: []domain.ChangedFile{{Path: "sidecar/browser-engine/index.ts", Status: "A", Added: 50}},
	}
	filtered, hadEdit := tr.FinalizeTurnChanges("r1", raw)
	if hadEdit || len(filtered.Files) != 0 {
		t.Fatalf("expected strictly read-only streamed turn to filter out all diffs, got hadEdit=%v tc=%+v", hadEdit, filtered)
	}

	// 4. apply_patch extracts Add/Update/Delete/Move paths accurately and ignores paths outside worktree.
	patch := strings.Join([]string{
		"*** Begin Patch",
		"*** Add File: sidecar/browser-engine/new.ts",
		"+export const a = 1;",
		"*** Update File: internal/app/app.go",
		"*** Move to: internal/app/app2.go",
		"*** Delete File: old.txt",
		"*** End Patch",
	}, "\n")
	cls, paths, foundAny, unparsed := classifyObservedTool("apply_patch", patch, wt)
	if cls != toolClassEdit || !foundAny || unparsed {
		t.Fatalf("expected parsed toolClassEdit for apply_patch, got cls=%v foundAny=%v unparsed=%v", cls, foundAny, unparsed)
	}
	slices.Sort(paths)
	want := []string{"internal/app/app.go", "internal/app/app2.go", "old.txt", "sidecar/browser-engine/new.ts"}
	if !slices.Equal(paths, want) {
		t.Fatalf("apply_patch extracted %v, want %v", paths, want)
	}

	// 5. Paths outside worktree are rejected.
	if rel, ok := normalizeWorkspaceRelPath(wt, "/other/dir/secret.md"); ok || rel != "" {
		t.Fatalf("expected outside path rejected, got rel=%q ok=%v", rel, ok)
	}
	if rel, ok := normalizeWorkspaceRelPath(`D:\code\Akivili`, `d:\code\akivili\internal\ui\chat.go`); !ok || rel != "internal/ui/chat.go" {
		t.Fatalf("expected Windows case-insensitive worktree path normalized, got rel=%q ok=%v", rel, ok)
	}
}
