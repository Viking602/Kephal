package app

import (
	"context"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/cua"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
)

func TestComputerRPCsAndSettingsPersistence(t *testing.T) {
	dir := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	db, err := store.Open(ctx, dir)
	if err != nil {
		cancel()
		t.Fatalf("store.Open: %v", err)
	}
	defer db.Close()

	a, err := New(ctx, dir, db, nil, cancel)
	if err != nil {
		t.Fatalf("app.New: %v", err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	// 1. computer.status returns disabled by default
	raw, err := a.Handle(ctx, ipc.Request{Method: "computer.status"})
	if err != nil {
		t.Fatalf("computer.status: %v", err)
	}
	st, ok := raw.(domain.ComputerState)
	if !ok {
		t.Fatalf("expected ComputerState, got %T", raw)
	}
	if st.Config.Enabled {
		t.Fatal("expected computer use disabled by default")
	}

	// 2. computer.set_enabled and computer.set_config persist to settings.json and survive ValidateRuntimeSettings
	paramsBytes, _ := json.Marshal(ComputerSetEnabledParams{Enabled: true})
	raw2, err := a.Handle(ctx, ipc.Request{Method: "computer.set_enabled", Params: paramsBytes})
	if err != nil {
		t.Fatalf("computer.set_enabled: %v", err)
	}
	st2 := raw2.(domain.ComputerState)
	if !st2.Config.Enabled || !st2.Config.IsAutoCheckEnabled() {
		t.Fatalf("expected computer use enabled with auto-check on by default, got %+v", st2.Config)
	}
	disableAuto := true
	cfgBytes, _ := json.Marshal(ComputerSetConfigParams{DisableAutoCheck: &disableAuto})
	rawCfg, err := a.Handle(ctx, ipc.Request{Method: "computer.set_config", Params: cfgBytes})
	if err != nil {
		t.Fatalf("computer.set_config: %v", err)
	}
	stCfg := rawCfg.(domain.ComputerState)
	if !stCfg.Config.Enabled || stCfg.Config.IsAutoCheckEnabled() {
		t.Fatalf("expected computer.set_config to disable auto-check while preserving Enabled=true, got %+v", stCfg.Config)
	}
	loaded, err := LoadRuntimeSettings(dir)
	if err != nil || !loaded.ComputerUse.Enabled || !loaded.ComputerUse.DisableAutoCheck {
		t.Fatalf("expected ComputerUse config persisted to settings.json: err=%v cfg=%+v", err, loaded.ComputerUse)
	}
	validated, err := ValidateRuntimeSettings(loaded)
	if err != nil || !validated.ComputerUse.Enabled || !validated.ComputerUse.DisableAutoCheck {
		t.Fatalf("ValidateRuntimeSettings dropped ComputerUse fields: err=%v cfg=%+v", err, validated.ComputerUse)
	}

	// 3. computer.list_tools rejects invalid/missing token
	badParams, _ := json.Marshal(ComputerListToolsParams{Token: "too-short"})
	if _, err := a.Handle(ctx, ipc.Request{Method: "computer.list_tools", Params: badParams}); err == nil {
		t.Fatal("expected invalid token to be rejected")
	}

	// 4. computer.list_tools accepts known thread token and returns progressive-disclosure catalog
	tok := domain.ID() + domain.ID()
	a.tools.mu.Lock()
	a.tools.threadTokens["thread-test"] = tok
	a.tools.mu.Unlock()

	okParams, _ := json.Marshal(ComputerListToolsParams{Token: tok, Names: []string{"status", "click"}})
	listRaw, err := a.Handle(ctx, ipc.Request{Method: "computer.list_tools", Params: okParams})
	if err != nil {
		t.Fatalf("computer.list_tools with thread token: %v", err)
	}
	listMap := listRaw.(map[string]any)
	tools := listMap["tools"].([]cua.ToolDefinition)
	if len(tools) != 2 {
		t.Fatalf("expected 2 filtered tools, got %d", len(tools))
	}
}
