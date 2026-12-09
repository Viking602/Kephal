package tools

import (
	"context"
	"encoding/json"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

func TestClampSubagentTotalTimeout(t *testing.T) {
	cases := []struct {
		in   int
		want time.Duration
	}{
		{0, 120 * time.Second},
		{-5, 120 * time.Second},
		{1, 5 * time.Second},
		{30, 30 * time.Second},
		{5000, 150 * time.Second},
	}
	for _, tc := range cases {
		if got := clampSubagentTotalTimeout(tc.in); got != tc.want {
			t.Fatalf("clampSubagentTotalTimeout(%d) = %v, want %v", tc.in, got, tc.want)
		}
	}
}

func TestAddSubagentToolsRegistersValidSchemas(t *testing.T) {
	server := mcp.NewServer(&mcp.Implementation{Name: "kephal-test", Version: "0.0.1"}, nil)
	addSubagentTools(server, ipc.Client{}, "test-token")

	tServer, tClient := mcp.NewInMemoryTransports()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	ss, err := server.Connect(ctx, tServer, nil)
	if err != nil {
		t.Fatalf("server.Connect failed: %v", err)
	}
	defer ss.Close()

	client := mcp.NewClient(&mcp.Implementation{Name: "kephal-test-client", Version: "0.0.1"}, nil)
	cs, err := client.Connect(ctx, tClient, nil)
	if err != nil {
		t.Fatalf("client.Connect failed: %v", err)
	}
	defer cs.Close()

	list, err := cs.ListTools(ctx, nil)
	if err != nil {
		t.Fatalf("ListTools failed: %v", err)
	}

	got := make(map[string]*mcp.Tool, len(list.Tools))
	for _, tool := range list.Tools {
		got[tool.Name] = tool
	}

	wantReadOnly := map[string]bool{
		"list_agents":       true,
		"delegate_task":     false,
		"subagent_wait":     true,
		"subagent_status":   true,
		"subagent_followup": false,
		"subagent_cancel":   false,
	}
	for name, expectRO := range wantReadOnly {
		tool, ok := got[name]
		if !ok {
			t.Fatalf("expected MCP tool %q to be registered; got %v", name, got)
		}
		if tool.InputSchema == nil {
			t.Fatalf("expected non-nil InputSchema for MCP tool %q", name)
		}
		if expectRO && (tool.Annotations == nil || !tool.Annotations.ReadOnlyHint) {
			t.Fatalf("expected ReadOnlyHint=true for MCP tool %q", name)
		}
	}
}

func TestSubagentMCPToolsPollCancelAndFreshDecode(t *testing.T) {
	dataDir := t.TempDir()
	ln, err := ipc.Listen(dataDir)
	if err != nil {
		t.Fatalf("ipc.Listen failed: %v", err)
	}
	defer ln.Close()

	var (
		mu             sync.Mutex
		startWaitSec   int
		waitCalls      int
		cancelledIDs   []string
		waitPollNotify = make(chan struct{}, 4)
		cancelNotify   = make(chan struct{}, 4)
	)

	srvCtx, cancelSrv := context.WithCancel(context.Background())
	defer cancelSrv()
	go func() {
		_ = ipc.Serve(srvCtx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			var p app.ToolParams
			if err := json.Unmarshal(req.Params, &p); err != nil {
				return nil, err
			}
			switch req.Method {
			case "tool.subagent_start":
				mu.Lock()
				startWaitSec = p.WaitSeconds
				mu.Unlock()
				return app.SubagentResult{SubagentID: "sub-poll-1", Status: "running", Agent: "codex"}, nil
			case "tool.subagent_wait":
				mu.Lock()
				waitCalls++
				callNum := waitCalls
				mu.Unlock()
				if p.ID == "sub-poll-1" {
					select {
					case waitPollNotify <- struct{}{}:
					default:
					}
					return app.SubagentWaitResult{
						Done:     false,
						TimedOut: true,
						Results:  []app.SubagentResult{{SubagentID: "sub-poll-1", Status: "running"}},
					}, nil
				}
				// Verify subagent_wait decodes into a fresh struct each poll even if Results shrinks.
				if callNum == 1 {
					return app.SubagentWaitResult{
						Done:     false,
						TimedOut: true,
						Results: []app.SubagentResult{
							{SubagentID: "sub-a", Status: "running"},
							{SubagentID: "sub-b", Status: "running"},
						},
					}, nil
				}
				return app.SubagentWaitResult{
					Done:    true,
					Results: []app.SubagentResult{{SubagentID: "sub-a", Status: "completed"}},
				}, nil
			case "tool.subagent_cancel":
				mu.Lock()
				cancelledIDs = append(cancelledIDs, p.ID)
				mu.Unlock()
				select {
				case cancelNotify <- struct{}{}:
				default:
				}
				return app.SubagentResult{SubagentID: p.ID, Status: "cancelled"}, nil
			default:
				return nil, errors.New("unexpected method: " + req.Method)
			}
		})
	}()

	server := mcp.NewServer(&mcp.Implementation{Name: "kephal-test", Version: "0.0.1"}, nil)
	addSubagentTools(server, ipc.Client{DataDir: dataDir}, "tok-1")
	tServer, tClient := mcp.NewInMemoryTransports()
	baseCtx, cancelBase := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancelBase()
	ss, err := server.Connect(baseCtx, tServer, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ss.Close()
	client := mcp.NewClient(&mcp.Implementation{Name: "kephal-test-client", Version: "0.0.1"}, nil)
	cs, err := client.Connect(baseCtx, tClient, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer cs.Close()

	// 1. delegate_task passes WaitSeconds=-1 and cancels subagent on ctx cancellation during poll.
	callCtx, cancelCall := context.WithCancel(baseCtx)
	doneCall := make(chan error, 1)
	go func() {
		_, err := cs.CallTool(callCtx, &mcp.CallToolParams{
			Name: "delegate_task",
			Arguments: map[string]any{
				"agent":  "codex",
				"prompt": "inspect code",
			},
		})
		doneCall <- err
	}()
	select {
	case <-waitPollNotify:
	case <-time.After(4 * time.Second):
		t.Fatal("expected delegate_task to enter pollSubagentResult")
	}
	cancelCall()
	<-doneCall
	select {
	case <-cancelNotify:
	case <-time.After(4 * time.Second):
		t.Fatal("expected tool.subagent_cancel after polling ctx cancellation")
	}
	mu.Lock()
	gotWaitSec := startWaitSec
	gotCancelled := append([]string(nil), cancelledIDs...)
	waitCalls = 0
	mu.Unlock()
	if gotWaitSec != -1 {
		t.Fatalf("expected WaitSeconds=-1 on initial subagent_start, got %d", gotWaitSec)
	}
	if len(gotCancelled) != 1 || gotCancelled[0] != "sub-poll-1" {
		t.Fatalf("expected subagent sub-poll-1 cancelled on ctx cancel, got %v", gotCancelled)
	}

	// 2. subagent_wait decodes each poll into a fresh struct (shrinking slice does not leave stale element).
	res, err := cs.CallTool(baseCtx, &mcp.CallToolParams{
		Name: "subagent_wait",
		Arguments: map[string]any{
			"subagent_ids": []string{"sub-a", "sub-b"},
		},
	})
	if err != nil {
		t.Fatalf("subagent_wait failed: %v", err)
	}
	var text string
	for _, c := range res.Content {
		if tc, ok := c.(*mcp.TextContent); ok {
			text = tc.Text
			break
		}
	}
	var out app.SubagentWaitResult
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("unmarshal subagent_wait output %q: %v", text, err)
	}
	if !out.Done || len(out.Results) != 1 || out.Results[0].SubagentID != "sub-a" || out.Results[0].Status != string(domain.Completed) {
		t.Fatalf("unexpected subagent_wait output after shrinking poll: %+v", out)
	}
}
