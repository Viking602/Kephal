package app

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"vortex/internal/browser"
	bAgent "vortex/internal/browser/agent"
	"vortex/internal/domain"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

func TestBrowserRPCsAndToolGrantAuth(t *testing.T) {
	dir := t.TempDir()
	projDir := filepath.Join(dir, "workspace")
	if err := os.MkdirAll(projDir, 0o755); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	db, err := store.Open(ctx, dir)
	if err != nil {
		cancel()
		t.Fatalf("store.Open: %v", err)
	}
	defer db.Close()

	rt := &askHoldRuntime{
		started: make(chan agent.Spec, 2),
		release: make(chan struct{}),
	}
	a, err := New(ctx, dir, db, map[string]agent.Adapter{"codex": rt}, cancel)
	if err != nil {
		t.Fatalf("app.New: %v", err)
	}
	defer func() {
		close(rt.release)
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, params any, out any) error {
		var b []byte
		if params != nil {
			b, err = json.Marshal(params)
			if err != nil {
				return err
			}
		}
		res, err := a.Handle(ctx, ipc.Request{Version: ipc.Version, RequestID: domain.ID(), CommandID: cmdID, Method: method, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				return err
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	// 1. browser.status returns ConnectInfo + empty tabs by default
	raw, err := a.Handle(ctx, ipc.Request{Method: "browser.status"})
	if err != nil {
		t.Fatalf("browser.status: %v", err)
	}
	st, ok := raw.(BrowserStateResponse)
	if !ok {
		t.Fatalf("expected BrowserStateResponse, got %T", raw)
	}
	if len(st.Tabs) != 0 {
		t.Fatalf("expected 0 tabs initially, got %d", len(st.Tabs))
	}
	if st.Engine.Status == "" {
		t.Fatal("expected non-empty engine status")
	}

	// 2. browser.list_tools & browser.call_tool reject invalid tokens
	badParams, _ := json.Marshal(BrowserListToolsParams{Token: "invalid"})
	if _, err := a.Handle(ctx, ipc.Request{Method: "browser.list_tools", Params: badParams}); err == nil {
		t.Fatal("expected invalid token to be rejected")
	}
	badCall, _ := json.Marshal(BrowserCallToolParams{Token: "invalid", Name: "browser_status"})
	if _, err := a.Handle(ctx, ipc.Request{Method: "browser.call_tool", Params: badCall}); err == nil {
		t.Fatal("expected invalid call_tool token to be rejected")
	}

	// 3. Start a real running turn to obtain a verified run grant token
	var proj domain.Project
	if err := call("project.import", "proj-br-1", ProjectParams{Path: projDir}, &proj); err != nil {
		t.Fatal(err)
	}
	var thr domain.Thread
	if err := call("thread.create", "thr-br-1", CreateParams{ProjectID: proj.ID, Runtime: "codex", Title: "Browser Thread"}, &thr); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-br-1", TextParams{ThreadID: thr.ID, Text: "check browser"}, nil); err != nil {
		t.Fatal(err)
	}
	var spec agent.Spec
	select {
	case spec = <-rt.started:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for run to start")
	}
	if spec.Tools == nil || spec.Tools.Token == "" {
		t.Fatal("expected valid live tool grant token")
	}

	// 4. browser.list_tools succeeds and returns full catalog
	okParams, _ := json.Marshal(BrowserListToolsParams{Token: spec.Tools.Token})
	listRaw, err := a.Handle(ctx, ipc.Request{Method: "browser.list_tools", Params: okParams})
	if err != nil {
		t.Fatalf("browser.list_tools: %v", err)
	}
	specs, ok := listRaw.([]bAgent.ToolDef)
	if !ok {
		t.Fatalf("expected []agent.ToolDef, got %T", listRaw)
	}
	if len(specs) < 8 {
		t.Fatalf("expected full browser tool catalog (>=8), got %d", len(specs))
	}

	// 5. browser.call_tool executes browser_status via verified run grant token
	callParams, _ := json.Marshal(BrowserCallToolParams{
		Token: spec.Tools.Token,
		Name:  "browser_status",
	})
	callRaw, err := a.Handle(ctx, ipc.Request{Method: "browser.call_tool", Params: callParams})
	if err != nil {
		t.Fatalf("browser.call_tool: %v", err)
	}
	res, ok := callRaw.(bAgent.CallResult)
	if !ok {
		t.Fatalf("expected agent.CallResult, got %T", callRaw)
	}
	if res.IsError {
		t.Fatalf("browser_status returned error: %+v", res.Payload)
	}

	// 6. browser.history returns empty slice cleanly
	histRaw, err := a.Handle(ctx, ipc.Request{Method: "browser.history"})
	if err != nil {
		t.Fatalf("browser.history: %v", err)
	}
	if _, ok := histRaw.([]browser.HistoryEntry); !ok {
		t.Fatalf("expected []browser.HistoryEntry, got %T", histRaw)
	}
}
