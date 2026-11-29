package app

import (
	"context"
	"testing"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

type stubPlannerAdapter struct {
	reply string
}

func (s stubPlannerAdapter) Probe(context.Context) agent.Info {
	return agent.Info{Available: true, Version: "stub"}
}

func (s stubPlannerAdapter) Execute(_ context.Context, _ agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	_ = sink.Update(agent.Update{ID: "m1", Kind: "assistant", Text: s.reply})
	return agent.Outcome{State: domain.Completed}
}

func TestBoardCRUDAndAgentGeneration(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer db.Close()

	adapters := map[string]agent.Adapter{
		"claude": stubPlannerAdapter{
			reply: "```json\n[{\"title\":\"编写 Ryn 点击帧率黑盒基准\",\"description\":\"隔离源码测试页面切换 TTFP\",\"agent\":\"codex\",\"workflow\":\"pr_merge\"},{\"title\":\"修复播放页重绘闪烁\",\"description\":\"定位冗余纹理上传并修复\",\"agent\":\"claude\",\"workflow\":\"bug_fix\"}]\n```",
		},
	}
	application, err := New(ctx, dir, db, adapters, cancel)
	if err != nil {
		t.Fatalf("New app: %v", err)
	}
	defer func() {
		cancel()
		application.Wait()
	}()

	callRPC := func(method string, payload any) BoardState {
		t.Helper()
		raw, _ := json.Marshal(payload)
		res, err := application.Handle(ctx, ipc.Request{Method: method, Params: raw})
		if err != nil {
			t.Fatalf("%s failed: %v", method, err)
		}
		b, _ := json.Marshal(res)
		var st BoardState
		if err := json.Unmarshal(b, &st); err != nil {
			t.Fatalf("unmarshal BoardState: %v", err)
		}
		return st
	}

	// 1. Human manual task creation.
	st := callRPC("board.create", BoardCreateParams{
		ProjectID:     "proj-1",
		Title:         "接入 Tern 多标签确认面板",
		Description:   "左侧进入 CLI 模式显示每个 Agent 的标签页",
		AssignedAgent: "agy",
	})
	if len(st.Items) != 1 || st.Items[0].AssignedAgent != "agy" || st.Items[0].Column != "backlog" {
		t.Fatalf("unexpected manual board item: %+v", st.Items)
	}

	// 2. GitHub issue import deduplication.
	st = callRPC("board.create", BoardCreateParams{
		ProjectID:     "proj-1",
		Title:         "Fix audio clock drift on pause",
		Source:        "github",
		IssueNumber:   88,
		IssueURL:      "https://github.com/example/ryn/issues/88",
		AssignedAgent: "claude",
	})
	st = callRPC("board.create", BoardCreateParams{
		ProjectID:   "proj-1",
		Title:       "Fix audio clock drift on pause",
		Source:      "github",
		IssueNumber: 88,
	})
	if len(st.Items) != 2 {
		t.Fatalf("expected deduplicated GitHub issue import (2 items total), got %d", len(st.Items))
	}

	// 3. Agent-generated tasks decomposition.
	st = callRPC("board.generate", BoardGenerateParams{
		ProjectID: "proj-1",
		Runtime:   "claude",
		Prompt:    "为 Ryn 播放器建立黑盒帧率基准并修复切页闪烁",
	})
	if len(st.Items) != 4 {
		t.Fatalf("expected 4 board items after AI generation, got %d", len(st.Items))
	}
	if st.Items[0].Source != "agent" || st.Items[0].Title != "编写 Ryn 点击帧率黑盒基准" {
		t.Fatalf("unexpected first AI-generated item: %+v", st.Items[0])
	}

	// 4. Column transition update.
	st = callRPC("board.update", BoardUpdateParams{
		ID:     st.Items[0].ID,
		Column: "review",
	})
	if st.Items[0].Column != "review" {
		t.Fatalf("expected column updated to review, got %q", st.Items[0].Column)
	}

	// 5. GitHub remote slug parser check.
	for remote, want := range map[string]string{
		"git@github.com:bintis/Akivili.git":    "bintis/Akivili",
		"https://github.com/egoist/mygo.git\n": "egoist/mygo",
		"ssh://git@github.com/qybaihe/mu":      "qybaihe/mu",
		"owner/repo":                           "owner/repo",
	} {
		if got := parseGitHubSlugFromRemote(remote); got != want {
			t.Fatalf("parseGitHubSlugFromRemote(%q) = %q, want %q", remote, got, want)
		}
	}
}

func TestBoardFetchGitHubIssuesUsesSilentGHRunner(t *testing.T) {
	called := false
	withFakeGH(t, "acme/vortex", "main", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		called = true
		if len(args) < 2 || args[0] != "issue" || args[1] != "list" {
			t.Fatalf("unexpected gh args: %v", args)
		}
		return []byte(`[
			{"number": 12, "title": "Silent gh call", "body": "no window", "state": "OPEN", "url": "https://github.com/acme/vortex/issues/12", "labels": [{"name": "bug"}]}
		]`), "", nil
	})

	issues, err := fetchGitHubIssues(context.Background(), "acme/vortex", t.TempDir())
	if err != nil {
		t.Fatalf("fetchGitHubIssues failed: %v", err)
	}
	if !called {
		t.Fatal("expected fetchGitHubIssues to route through ghRunCmdFn")
	}
	if len(issues) != 1 || issues[0].Number != 12 || issues[0].State != "open" {
		t.Fatalf("unexpected issues: %+v", issues)
	}
}
