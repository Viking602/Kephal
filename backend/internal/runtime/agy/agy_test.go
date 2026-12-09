package agy

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func TestHeadlessPermissionFailureAndExplicitResume(t *testing.T) {
	codec := Codec{}
	args := codec.Args(domain.Thread{ProviderID: "existing-conversation"})
	if !slices.Equal(args[len(args)-2:], []string{"--conversation", "existing-conversation"}) {
		t.Fatalf("conversation was not explicitly resumed: %v", args)
	}
	step := json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"existing-conversation","step_index":4,"step_type":"tool","tool_name":"write_to_file","state":"DONE","tool_info":{"error":{"message":"permission denied"}}}}`)
	got, err := codec.Decode(step)
	if err != nil || !got.Denied || got.SessionID != "existing-conversation" || len(got.Updates) != 1 || got.Updates[0].Status != "failed" {
		t.Fatalf("permission denial was not mapped: %+v, %v", got, err)
	}
	result := json.RawMessage(`{"event":"result","result":{"conversation_id":"existing-conversation","status":"SUCCESS","response":"Finished.","usage":{"total_tokens":27}}}`)
	got, err = codec.Decode(result)
	if err != nil || got.Result == nil || got.Result.State != domain.Completed || len(got.Updates) != 2 {
		t.Fatalf("result was not mapped: %+v, %v", got, err)
	}
}

func TestLaunchModesBypassAndAuto(t *testing.T) {
	codec := Codec{}

	bypassArgs, err := codec.ArgsFor(
		domain.Thread{ProviderID: "conv-1"},
		domain.RuntimeConfig{Mode: domain.ModeBypass, Model: "gemini-3-pro", Effort: domain.EffortHigh, ExtraArgs: "--sandbox"},
	)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(bypassArgs, "--dangerously-skip-permissions") {
		t.Fatalf("missing --dangerously-skip-permissions: %v", bypassArgs)
	}
	if !slices.Contains(bypassArgs, "gemini-3-pro") || !slices.Contains(bypassArgs, "--sandbox") {
		t.Fatalf("missing model or extra args: %v", bypassArgs)
	}
	effIdx := slices.Index(bypassArgs, "--effort")
	if effIdx < 0 || bypassArgs[effIdx+1] != "high" {
		t.Fatalf("expected --effort high: %v", bypassArgs)
	}

	autoArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeAuto}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	mi := slices.Index(autoArgs, "--mode")
	if mi < 0 || autoArgs[mi+1] != "auto" {
		t.Fatalf("expected --mode auto: %v", autoArgs)
	}

	editsArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeAutoAcceptEdits}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	mi = slices.Index(editsArgs, "--mode")
	if mi < 0 || editsArgs[mi+1] != "accept-edits" {
		t.Fatalf("expected --mode accept-edits: %v", editsArgs)
	}

	supArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeApprovalRequired}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	if slices.Contains(supArgs, "--dangerously-skip-permissions") || slices.Contains(supArgs, "--mode") {
		t.Fatalf("supervised mode should use CLI default flags: %v", supArgs)
	}
}

func TestParseModelsOutput(t *testing.T) {
	raw := "\r⠋ Fetching available models...\rgemini-4-neon-high\tGemini 4 Neon (High)\n" +
		"gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\n" +
		"gemini-4-neon-medium\tGemini 4 Neon (Medium)\n" +
		"gemini-4-neon-low\tGemini 4 Neon (Low)\n" +
		"gemini-4-carbon-medium\tGemini 4 Carbon (Medium)\n" +
		"gemini-4-carbon-high\tGemini 4 Carbon (High)\n" +
		"gemini-4-carbon-low\tGemini 4 Carbon (Low)\n" +
		"gemini-pro-orchestrator-neon   Orchestrator (Neon)\n" +
		"claude-opus-5-5-low\tClaude Opus 5.5 (Low)\n" +
		"claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)\n" +
		"claude-opus-5-5-high\tClaude Opus 5.5 (High)\n" +
		"gpt-oss-120b-medium\tGPT-OSS 120B (Medium)\n"

	models := ParseModelsOutput(raw)
	if len(models) != 5 {
		t.Fatalf("expected 5 grouped models, got %d: %+v", len(models), models)
	}
	if models[0].ID != "gemini-4-neon" || models[0].Name != "Gemini 4 Neon" || !models[0].IsDefault || models[0].DefaultEffort != domain.EffortHigh {
		t.Fatalf("unexpected neon entry: %+v", models[0])
	}
	wantNeonEfforts := []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}
	if !slices.Equal(models[0].Efforts, wantNeonEfforts) {
		t.Fatalf("unexpected neon efforts: got %v want %v", models[0].Efforts, wantNeonEfforts)
	}
	if models[1].ID != "gemini-4-carbon" || len(models[1].Efforts) != 3 {
		t.Fatalf("unexpected carbon entry: %+v", models[1])
	}
	if models[2].ID != "gemini-pro-orchestrator-neon" || models[2].Name != "Orchestrator (Neon)" || len(models[2].Efforts) != 0 {
		t.Fatalf("unexpected orchestrator entry: %+v", models[2])
	}
	if models[3].ID != "claude-opus-5-5" || models[3].Name != "Claude Opus 5.5" || len(models[3].Efforts) != 3 {
		t.Fatalf("unexpected claude-opus entry: %+v", models[3])
	}
	// Single-variant model stays unstripped
	if models[4].ID != "gpt-oss-120b-medium" || models[4].Name != "GPT-OSS 120B (Medium)" || len(models[4].Efforts) != 0 {
		t.Fatalf("unexpected single-variant entry: %+v", models[4])
	}
}

func TestAGYInputWithAttachmentsIncludesSavedPath(t *testing.T) {
	payload := (Codec{}).InputWithAttachments("", []domain.Attachment{
		{ID: "a1", Name: "ui.png", Path: "/tmp/ui.png", MIMEType: "image/png"},
		{ID: "a2", Name: "tasks.csv", Path: "/tmp/tasks.csv", MIMEType: "text/csv"},
	})
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(raw, []byte(`/tmp/ui.png`)) || !bytes.Contains(raw, []byte(`Attached image`)) {
		t.Fatalf("expected AGY input to carry saved image path, got %s", string(raw))
	}
	if !bytes.Contains(raw, []byte("/tmp/tasks.csv")) || !bytes.Contains(raw, []byte("Attached file")) {
		t.Fatalf("expected AGY input to carry saved file path, got %s", string(raw))
	}
}

func TestAGYFullStreamEventsAndEmptyDoneFinalization(t *testing.T) {
	codec := Codec{}

	// 1. Terminal DONE frame with empty text_delta MUST emit Status="completed" so streaming stops!
	evDone, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,"step_type":"agent_response","state":"DONE","text_delta":""}}`))
	if err != nil || len(evDone.Updates) != 1 || evDone.Updates[0].Status != "completed" || !evDone.Updates[0].Append {
		t.Fatalf("expected DONE frame with empty text_delta to finalize assistant status, got %+v err=%v", evDone, err)
	}

	// 2. Clean tool payload (no literal "null") + live step usage
	evTool, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":3,"step_type":"tool","tool_name":"edit_file","state":"RUNNING","tool_info":{"parameters":{"Path":"a.go"},"output":null},"usage":{"input_tokens":500,"output_tokens":120,"total_tokens":620}}}`))
	if err != nil || len(evTool.Updates) != 1 || bytes.Contains([]byte(evTool.Updates[0].Text), []byte("null")) || evTool.Usage == nil || evTool.Usage.OutputTokens != 120 {
		t.Fatalf("expected clean tool payload and live step usage, got %+v err=%v", evTool, err)
	}

	// 3. Plan, checkpoint, and top-level error events
	evPlan, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":4,"step_type":"plan","state":"RUNNING","plan":[{"step":"Inspect CLI","status":"completed"},{"step":"Render UI","status":"inProgress"}]}}`))
	if err != nil || len(evPlan.Updates) != 1 || evPlan.Updates[0].Kind != "plan" {
		t.Fatalf("expected plan update, got %+v err=%v", evPlan, err)
	}
	evCp, err := codec.Decode(json.RawMessage(`{"event":"checkpoint","conversation_id":"c1","checkpoint":{"summary":"Before refactor"}}`))
	if err != nil || len(evCp.Updates) != 1 || evCp.Updates[0].Kind != "event" || evCp.Updates[0].Title != "checkpoint" {
		t.Fatalf("expected checkpoint event, got %+v err=%v", evCp, err)
	}
	evErr, err := codec.Decode(json.RawMessage(`{"event":"error","conversation_id":"c1","message":"upstream timeout"}`))
	if err != nil || len(evErr.Updates) != 1 || evErr.Updates[0].Kind != "diagnostic" || evErr.Updates[0].Title != "error" {
		t.Fatalf("expected diagnostic error event, got %+v err=%v", evErr, err)
	}
	evCancel, err := codec.Decode(json.RawMessage(`{"event":"result","result":{"conversation_id":"c1","status":"CANCELLED","message":"User cancelled"}}`))
	if err != nil || evCancel.Result == nil || evCancel.Result.State != domain.Cancelled {
		t.Fatalf("expected CANCELLED result mapping, got %+v err=%v", evCancel, err)
	}
}

func TestAGYEnvDisablesAutoUpdateByDefault(t *testing.T) {
	t.Setenv("AGY_CLI_DISABLE_AUTO_UPDATE", "")
	// t.Setenv sets an empty value; unset explicitly to exercise the default path.
	env := agyEnv([]domain.EnvVar{{Key: "AGY_CLI_DISABLE_AUTO_UPDATE", Value: "false"}})
	if !slices.Contains(env, "AGY_CLI_DISABLE_AUTO_UPDATE=false") {
		t.Fatalf("expected explicit user override to win, got %v", env)
	}
	if slices.Contains(env, "AGY_CLI_DISABLE_AUTO_UPDATE=true") {
		t.Fatalf("default must not duplicate explicit override, got %v", env)
	}
}

func TestAGYEnvDefaultsTrueWhenUnset(t *testing.T) {
	// Ensure default value is literally "true" (AGY ignores "1").
	t.Setenv("AGY_CLI_DISABLE_AUTO_UPDATE", "placeholder")
	// Remove from process env for this subtest so agyEnv injects the default.
	// Using os.Unsetenv is safe because t.Setenv already registered restoration.
	if err := os.Unsetenv("AGY_CLI_DISABLE_AUTO_UPDATE"); err != nil {
		t.Fatal(err)
	}
	env := agyEnv(nil)
	if !slices.Contains(env, "AGY_CLI_DISABLE_AUTO_UPDATE=true") {
		t.Fatalf("expected AGY_CLI_DISABLE_AUTO_UPDATE=true by default, got %v", env)
	}
}

func TestAGYCacheReadAndWriteTokens(t *testing.T) {
	codec := Codec{}

	// Standard AGY stream-json result usage (input_tokens is uncached; total = input + output + cache_read + cache_write)
	evRes, err := codec.Decode(json.RawMessage(`{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"Done.","usage":{"input_tokens":139406,"output_tokens":12833,"cache_read_tokens":2382158,"cache_write_tokens":0,"total_tokens":2534397}}}`))
	if err != nil || evRes.Usage == nil {
		t.Fatalf("expected AGY result usage, got %+v err=%v", evRes, err)
	}
	if evRes.Usage.InputTokens != 139406 || evRes.Usage.CacheReadTokens != 2382158 || evRes.Usage.OutputTokens != 12833 || evRes.Usage.TotalTokens != 2534397 {
		t.Fatalf("unexpected AGY cache usage: %+v", evRes.Usage)
	}
	if hit, ok := evRes.Usage.CacheHitRate(); !ok || hit < 94.4 || hit > 94.5 {
		t.Fatalf("expected ~94.5%% cache hit rate, got %.2f%% ok=%v", hit, ok)
	}

	// Guard against inclusive input_tokens variant (e.g. OpenAI-style cached_tokens included inside input_tokens)
	evInc, err := codec.Decode(json.RawMessage(`{"event":"usage","conversation_id":"c1","usage":{"input_tokens":20000,"cached_tokens":18000,"output_tokens":500,"total_tokens":20500}}`))
	if err != nil || evInc.Usage == nil {
		t.Fatalf("expected AGY usage event, got %+v err=%v", evInc, err)
	}
	if evInc.Usage.InputTokens != 2000 || evInc.Usage.CacheReadTokens != 18000 || evInc.Usage.TotalTokens != 20500 {
		t.Fatalf("expected inclusive cached_tokens to normalize to uncached 2000, got %+v", evInc.Usage)
	}

	// Real live AGY v1.5.13 wire format:
	// 1) Turn 1 cold cache: explicit cache_read_tokens=0 -> CacheKnown=true, 0.0% hit
	dec1 := codec.NewDecoder()
	evT1, err := dec1.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"\n","usage":{"input_tokens":10025,"output_tokens":21,"thinking_tokens":19,"cache_read_tokens":0,"total_tokens":10046}}}`))
	if err != nil || evT1.Usage == nil || !evT1.Usage.CacheKnown || evT1.Usage.InputTokens != 10025 || evT1.Usage.TotalTokens != 10046 {
		t.Fatalf("unexpected AGY Turn 1 cold-cache usage: %+v err=%v", evT1.Usage, err)
	}
	if hit, ok := evT1.Usage.CacheHitRate(); !ok || hit != 0 {
		t.Fatalf("expected explicit 0.0%% hit on cold AGY turn, got %.2f%% ok=%v", hit, ok)
	}

	// 2) Turn 2 resumed conversation: step_update.usage is per-step (total_tokens excludes cache_read_tokens),
	//    while result.usage is conversation-cumulative (12311 = Turn 1 + Turn 2).
	//    Decoder MUST keep Turn 2's exact per-turn step sum (2286 in, 7968 cache_read, 24 out, 10278 total)
	//    and NEVER double-count Turn 1 or subtract cache_read_tokens from input_tokens!
	dec2 := codec.NewDecoder()
	evStep4, err := dec2.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":4,"state":"DONE","step_type":"agent_response","text_delta":"\n","usage":{"input_tokens":2286,"output_tokens":24,"thinking_tokens":21,"cache_read_tokens":7968,"total_tokens":2310}}}`))
	if err != nil || evStep4.Usage == nil {
		t.Fatalf("expected step 4 usage, got %+v err=%v", evStep4, err)
	}
	if evStep4.Usage.InputTokens != 2286 || evStep4.Usage.CacheReadTokens != 7968 || evStep4.Usage.OutputTokens != 24 || evStep4.Usage.TotalTokens != 10278 {
		t.Fatalf("unexpected AGY Turn 2 step usage: %+v", evStep4.Usage)
	}
	evRes2, err := dec2.Decode(json.RawMessage(`{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"OK2\n","num_turns":2,"usage":{"input_tokens":12311,"output_tokens":45,"thinking_tokens":40,"cache_read_tokens":7968,"total_tokens":12356}}}`))
	if err != nil || evRes2.Usage == nil {
		t.Fatalf("expected Turn 2 result usage, got %+v err=%v", evRes2, err)
	}
	if evRes2.Usage.InputTokens != 2286 || evRes2.Usage.CacheReadTokens != 7968 || evRes2.Usage.OutputTokens != 24 || evRes2.Usage.TotalTokens != 10278 {
		t.Fatalf("Turn 2 result must NOT double-count Turn 1 from cumulative result.usage, got %+v", evRes2.Usage)
	}

	// 3) Input > cache_read when AGY total_tokens == input + output (must NOT subtract cache_read from input!)
	evNoSub, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":5,"state":"DONE","step_type":"agent_response","usage":{"input_tokens":5000,"output_tokens":24,"cache_read_tokens":1000,"total_tokens":5024}}}`))
	if err != nil || evNoSub.Usage == nil || evNoSub.Usage.InputTokens != 5000 || evNoSub.Usage.CacheReadTokens != 1000 || evNoSub.Usage.TotalTokens != 6024 {
		t.Fatalf("AGY uncached input_tokens must never be reduced by cache_read_tokens: %+v err=%v", evNoSub.Usage, err)
	}

	// 4) Multi-step AGY turn: ContextTokens must reflect the highest step_index occupancy, NOT sum of all steps!
	decMulti := codec.NewDecoder()
	_, err = decMulti.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c2","step_index":1,"state":"DONE","step_type":"tool","usage":{"input_tokens":4000,"cache_read_tokens":20000,"output_tokens":100,"total_tokens":4100}}}`))
	if err != nil {
		t.Fatal(err)
	}
	evS2, err := decMulti.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c2","step_index":2,"state":"DONE","step_type":"agent_response","usage":{"input_tokens":1500,"cache_read_tokens":25000,"output_tokens":200,"total_tokens":1700}}}`))
	if err != nil || evS2.Usage == nil {
		t.Fatalf("expected step 2 usage: %+v err=%v", evS2, err)
	}
	if evS2.Usage.TotalTokens != (24100+26700) || evS2.Usage.ContextTokens != 26700 {
		t.Fatalf("expected multi-step TotalTokens=%d ContextTokens=26700 (step 2 only), got %+v", 24100+26700, evS2.Usage)
	}
}

func TestAGYThinkingFieldVariants(t *testing.T) {
	codec := Codec{}
	ev1, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":1,"state":"ACTIVE","step_type":"reasoning","thinking_delta":"Comparing options"}}`))
	if err != nil || len(ev1.Updates) != 1 || ev1.Updates[0].Kind != "reasoning" || ev1.Updates[0].Text != "Comparing options" {
		t.Fatalf("expected reasoning step_type thinking_delta decoded, got %+v err=%v", ev1.Updates, err)
	}
	ev2, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,"state":"ACTIVE","step_type":"agent_response","thought_delta":"Checking edge case","text_delta":"Answer"}}`))
	if err != nil || len(ev2.Updates) != 2 || ev2.Updates[0].Kind != "reasoning" || ev2.Updates[1].Kind != "assistant" {
		t.Fatalf("expected inline thought_delta + text_delta decoded, got %+v err=%v", ev2.Updates, err)
	}

	// Polymorphic AGY fields: array content, wrapped object plan, string checkpoint, tool_info.name fallback.
	evArr, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":3,"state":"DONE","step_type":"agent_response","content":[{"type":"text","text":"Part A"},{"type":"text","text":"Part B"}]}}`))
	if err != nil || len(evArr.Updates) != 1 || evArr.Updates[0].Text != "Part A\nPart B" {
		t.Fatalf("expected array step_update.content decoded cleanly, got %+v err=%v", evArr.Updates, err)
	}
	evPlan, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":4,"state":"ACTIVE","step_type":"plan","plan":{"steps":[{"step":"Audit codecs","status":"completed"}]}}}`))
	if err != nil || len(evPlan.Updates) != 1 || evPlan.Updates[0].Kind != "plan" || !strings.Contains(evPlan.Updates[0].Text, "Audit codecs") {
		t.Fatalf("expected object-wrapped step_update.plan decoded cleanly, got %+v err=%v", evPlan.Updates, err)
	}
	evCp, err := codec.Decode(json.RawMessage(`{"event":"checkpoint","conversation_id":"c1","checkpoint":"Saved snapshot"}`))
	if err != nil || len(evCp.Updates) != 1 || evCp.Updates[0].Kind != "event" || !strings.Contains(evCp.Updates[0].Text, "Saved snapshot") {
		t.Fatalf("expected string checkpoint decoded cleanly, got %+v err=%v", evCp.Updates, err)
	}
	evTool, err := codec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"c1","step_index":5,"state":"DONE","step_type":"tool","tool_info":{"name":"read_file","parameters":{"Path":"go.mod"},"output":"ok"}}}`))
	if err != nil || len(evTool.Updates) != 1 || evTool.Updates[0].Title != "read_file" {
		t.Fatalf("expected tool_info.name fallback when tool_name is omitted, got %+v err=%v", evTool.Updates, err)
	}
}

func TestAGYOrchestratorCatalogConsolidationAndLaunchArgs(t *testing.T) {
	raw := strings.Join([]string{
		"gemini-4-neon-high             Gemini 4 Neon (High)",
		"gemini-4-neon-xhigh            Gemini 4 Neon (XHigh)",
		"gemini-4-neon-medium           Gemini 4 Neon (Medium)",
		"gemini-4-neon-low              Gemini 4 Neon (Low)",
		"gemini-4-carbon-high           Gemini 4 Carbon (High)",
		"gemini-4-carbon-low            Gemini 4 Carbon (Low)",
		"gemini-4-argon-high            Gemini 4 Argon (High)",
		"gemini-4-argon-low             Gemini 4 Argon (Low)",
		"gemini-4-hydrogen-high         Gemini 4 Hydrogen (High)",
		"gemini-4-hydrogen-xhigh        Gemini 4 Hydrogen (XHigh)",
		"gemini-4-hydrogen-low          Gemini 4 Hydrogen (Low)",
		"gemini-pro-orchestrator-neon   Orchestrator (Neon)",
		"gemini-pro-orchestrator        Orchestrator (Carbon)",
		"gemini-pro-orchestrator-argon  Orchestrator (Argon)",
		"claude-opus-5-5-high           Claude Opus 5.5 (High)",
		"claude-opus-5-5-low            Claude Opus 5.5 (Low)",
		"claude-sonnet-5-5-high         Claude Sonnet 5.5 (High)",
		"claude-sonnet-5-5-low          Claude Sonnet 5.5 (Low)",
	}, "\n")

	models := ParseModelsOutput(raw)
	var orch *domain.ModelInfo
	orchCount := 0
	for i := range models {
		if domain.IsOrchestratorModel(models[i].ID) {
			orch = &models[i]
			orchCount++
		}
	}
	if orchCount != 1 || orch == nil {
		t.Fatalf("expected 3 orchestrator variants collapsed into 1 row, got count=%d models=%+v", orchCount, models)
	}
	if orch.ID != "gemini-pro-orchestrator-neon" || orch.Name != "Orchestrator" {
		t.Fatalf("unexpected unified orchestrator entry: %+v", *orch)
	}
	if !orch.MatchesID("gemini-pro-orchestrator") || !orch.MatchesID("gemini-pro-orchestrator-argon") {
		t.Fatalf("expected unified orchestrator to match legacy variant aliases, got %+v", orch.Aliases)
	}
	if orch.Orchestrator == nil || len(orch.Orchestrator.Planners) != 4 || len(orch.Orchestrator.Executors) != 2 {
		t.Fatalf("expected 4 planners and 2 executors, got %+v", orch.Orchestrator)
	}
	if orch.Orchestrator.Planners[0] != "gemini-4-neon" || orch.Orchestrator.Planners[3] != "claude-opus-5-5" {
		t.Fatalf("unexpected planner order: %+v", orch.Orchestrator.Planners)
	}
	if orch.Orchestrator.Executors[0] != "gemini-4-hydrogen" || orch.Orchestrator.Executors[1] != "claude-sonnet-5-5" {
		t.Fatalf("unexpected executor order: %+v", orch.Orchestrator.Executors)
	}

	// Orchestrator launch MUST omit --effort (AGY CLI rejects --effort on orchestrator models)
	// and pass Planner/Executor variants via --settings.
	args, err := (Codec{}).ArgsFor(
		domain.Thread{
			Runtime: "agy",
			Model:   "gemini-pro-orchestrator-neon",
			Effort:  domain.EffortHigh,
			Orchestrator: &domain.OrchestratorConfig{
				PlannerModel:   "claude-opus-5-5",
				PlannerEffort:  domain.EffortHigh,
				ExecutorModel:  "gemini-4-hydrogen",
				ExecutorEffort: domain.EffortXHigh,
			},
		},
		domain.RuntimeConfig{Effort: domain.EffortMedium},
	)
	if err != nil {
		t.Fatal(err)
	}
	for _, a := range args {
		if a == "--effort" {
			t.Fatalf("orchestrator args must not include --effort, got %v", args)
		}
	}
	settingsIdx := -1
	for i, a := range args {
		if a == "--settings" && i+1 < len(args) {
			settingsIdx = i + 1
			break
		}
	}
	if settingsIdx < 0 {
		t.Fatalf("expected --settings in orchestrator args, got %v", args)
	}
	var parsed struct {
		Orchestrator struct {
			Planner  string `json:"planner"`
			Executor string `json:"executor"`
		} `json:"orchestrator"`
	}
	if err := json.Unmarshal([]byte(args[settingsIdx]), &parsed); err != nil {
		t.Fatalf("invalid --settings JSON %q: %v", args[settingsIdx], err)
	}
	if parsed.Orchestrator.Planner != "claude-opus-5-5-high" || parsed.Orchestrator.Executor != "gemini-4-hydrogen-xhigh" {
		t.Fatalf("unexpected orchestrator settings payload: %+v", parsed.Orchestrator)
	}
}

func TestAGYTranscriptRecoversThinkingEditArgsAndOutput(t *testing.T) {
	root := t.TempDir()
	prevRootFn := agyTranscriptRootFn
	agyTranscriptRootFn = func() string { return root }
	t.Cleanup(func() { agyTranscriptRootFn = prevRootFn })

	const convID = "conv-live-tx-1"
	logsDir := filepath.Join(root, convID, ".system_generated", "logs")
	if err := os.MkdirAll(logsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	txPath := filepath.Join(logsDir, "transcript_full.jsonl")
	appendLine := func(line string) {
		t.Helper()
		f, err := os.OpenFile(txPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = f.Close() }()
		if _, err := f.WriteString(line + "\n"); err != nil {
			t.Fatal(err)
		}
	}

	codec := Codec{}
	dec := codec.NewDecoder()

	// 1. Init event on fresh conversation.
	if _, err := dec.Decode(json.RawMessage(`{"event":"init","conversation_id":"` + convID + `","init":{"model":"gemini-4-neon-high"}}`)); err != nil {
		t.Fatal(err)
	}

	// 2. AGY flushes PLANNER_RESPONSE (step 1) with thinking + parallel edit_file & write_file args.
	appendLine(`{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"Need to widen sidebar project pills and add a helper file.","tool_calls":[{"name":"edit_file","args":{"Path":"C:/repo/internal/ui/nebula_sidebar.go","Target":"oldLine := 1\nkeep := 2","Replacement":"newLineA := 1\nnewLineB := 2\nkeep := 2"}},{"name":"write_file","args":{"Path":"C:/repo/internal/ui/helper.go","Content":"package ui\n\nfunc helper() {}\n","Overwrite":true}}]}`)

	// stdout emits agent_response DONE with thinking_tokens > 0 and NO thinking text field.
	evThink, err := dec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"","usage":{"input_tokens":1200,"output_tokens":45,"thinking_tokens":91,"total_tokens":1245}}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(evThink.Updates) < 2 || evThink.Updates[0].Kind != "reasoning" || !strings.Contains(evThink.Updates[0].Text, "widen sidebar project pills") {
		t.Fatalf("expected thinking recovered from transcript_full.jsonl, got %+v", evThink.Updates)
	}

	// 3. stdout emits ACTIVE edit_file (step 2) with Target/Replacement stripped (Path only).
	evEditActive, err := dec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":2,"state":"ACTIVE","step_type":"tool","tool_name":"edit_file","tool_info":{"parameters":{"Path":"C:/repo/internal/ui/nebula_sidebar.go"},"output":null}}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(evEditActive.Updates) != 1 || evEditActive.Updates[0].Kind != "tool" {
		t.Fatalf("expected 1 tool update (without duplicate thinking), got %+v", evEditActive.Updates)
	}
	if !strings.Contains(evEditActive.Updates[0].Text, `"Target"`) || !strings.Contains(evEditActive.Updates[0].Text, `"Replacement"`) {
		t.Fatalf("expected enriched Target/Replacement on ACTIVE edit_file, got %q", evEditActive.Updates[0].Text)
	}

	// 4. AGY flushes GENERIC tool result for step 2, then stdout emits DONE with output:null.
	appendLine(`{"step_index":2,"type":"GENERIC","status":"DONE","content":"Created At: 2026-11-24T20:00:00Z\nCompleted At: 2026-11-24T20:00:01Z\nMade 1 replacement in C:/repo/internal/ui/nebula_sidebar.go starting at line 10 (+2/-1 lines)."}`)
	evEditDone, err := dec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":2,"state":"DONE","step_type":"tool","tool_name":"edit_file","tool_info":{"parameters":{"Path":"C:/repo/internal/ui/nebula_sidebar.go"},"output":null}}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(evEditDone.Updates) != 1 || !strings.Contains(evEditDone.Updates[0].Text, `"Replacement"`) ||
		!strings.Contains(evEditDone.Updates[0].Text, `(+2/-1 lines)`) ||
		strings.Contains(evEditDone.Updates[0].Text, "Created At:") {
		t.Fatalf("expected enriched edit_file DONE payload + clean output summary, got %q", evEditDone.Updates[0].Text)
	}

	// 5. Parallel write_file (step 3) recovers Content from transcript.
	evWriteDone, err := dec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":3,"state":"DONE","step_type":"tool","tool_name":"write_file","tool_info":{"parameters":{"Path":"C:/repo/internal/ui/helper.go"},"output":null}}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(evWriteDone.Updates) != 1 || !strings.Contains(evWriteDone.Updates[0].Text, `"Content"`) || !strings.Contains(evWriteDone.Updates[0].Text, "func helper()") {
		t.Fatalf("expected enriched Content on write_file, got %q", evWriteDone.Updates[0].Text)
	}

	// 6. Pure tool-only planner step (step 4) where stdout jumps straight to tool step 5
	//    without emitting agent_response DONE: tool frame must emit step 4's thinking right before the tool.
	appendLine(`{"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"Verify layout.go spacing next.","tool_calls":[{"name":"edit_file","args":{"Path":"C:/repo/internal/ui/layout.go","Target":"gap := 4","Replacement":"gap := 6"}}]}`)
	evToolWithThink, err := dec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":5,"state":"ACTIVE","step_type":"tool","tool_name":"edit_file","tool_info":{"parameters":{"Path":"C:/repo/internal/ui/layout.go"}}}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(evToolWithThink.Updates) != 2 || evToolWithThink.Updates[0].Kind != "reasoning" ||
		!strings.Contains(evToolWithThink.Updates[0].Text, "Verify layout.go spacing") ||
		evToolWithThink.Updates[1].Kind != "tool" || !strings.Contains(evToolWithThink.Updates[1].Text, "gap := 6") {
		t.Fatalf("expected planner thinking prepended before tool update, got %+v", evToolWithThink.Updates)
	}

	// 7. Resumed Turn 2: seedExisting on `init` prevents re-emitting Turn 1's thinking.
	decTurn2 := codec.NewDecoder()
	if _, err := decTurn2.Decode(json.RawMessage(`{"event":"init","conversation_id":"` + convID + `","init":{"model":"gemini-4-neon-high"}}`)); err != nil {
		t.Fatal(err)
	}
	appendLine(`{"step_index":8,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"Turn 2 fresh reasoning."}`)
	evOldReplay, err := decTurn2.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":""}}`))
	if err != nil {
		t.Fatal(err)
	}
	for _, u := range evOldReplay.Updates {
		if u.Kind == "reasoning" {
			t.Fatalf("resumed turn must NOT re-emit prior turn thinking, got %+v", evOldReplay.Updates)
		}
	}
	evTurn2Think, err := decTurn2.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":8,"state":"DONE","step_type":"agent_response","text_delta":""}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(evTurn2Think.Updates) < 2 || evTurn2Think.Updates[0].Kind != "reasoning" || evTurn2Think.Updates[0].Text != "Turn 2 fresh reasoning." {
		t.Fatalf("expected Turn 2 thinking emitted cleanly, got %+v", evTurn2Think.Updates)
	}
}

func TestAGYCompactTranscriptDoubleEncodedArgsFallback(t *testing.T) {
	root := t.TempDir()
	prevRootFn := agyTranscriptRootFn
	agyTranscriptRootFn = func() string { return root }
	t.Cleanup(func() { agyTranscriptRootFn = prevRootFn })

	const convID = "conv-compact-tx"
	logsDir := filepath.Join(root, convID, ".system_generated", "logs")
	if err := os.MkdirAll(logsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	compactPath := filepath.Join(logsDir, "transcript.jsonl")
	// Compact transcript.jsonl sometimes double-encodes string values like `"\"a\""`.
	line := `{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"Compact thought","tool_calls":[{"name":"edit_file","args":{"Path":"\"C:/repo/a.go\"","Target":"\"alpha\"","Replacement":"\"beta\\ngamma\""}}]}` + "\n"
	if err := os.WriteFile(compactPath, []byte(line), 0o644); err != nil {
		t.Fatal(err)
	}

	dec := (Codec{}).NewDecoder()
	ev, err := dec.Decode(json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"` + convID + `","step_index":2,"state":"DONE","step_type":"tool","tool_name":"edit_file","tool_info":{"parameters":{"Path":"C:/repo/a.go"}}}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(ev.Updates) != 2 || ev.Updates[0].Kind != "reasoning" || ev.Updates[1].Kind != "tool" {
		t.Fatalf("expected reasoning + enriched tool from compact transcript, got %+v", ev.Updates)
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(ev.Updates[1].Text), &obj); err != nil {
		t.Fatalf("expected valid JSON tool text, got %q err=%v", ev.Updates[1].Text, err)
	}
	if obj["Target"] != "alpha" || obj["Replacement"] != "beta\ngamma" {
		t.Fatalf("expected double-encoded compact strings normalized cleanly, got %+v", obj)
	}
}

func TestAGYStreamResultMarksBareVerificationSilentRetry(t *testing.T) {
	dec := (Codec{}).NewDecoder()
	evBare, err := dec.Decode(json.RawMessage(`{"event":"result","result":{"conversation_id":"c1","status":"FAILED","error":"PERMISSION_DENIED (code 403): Verify your account to continue."}}`))
	if err != nil {
		t.Fatal(err)
	}
	if evBare.Result == nil || evBare.Result.State != domain.Failed || !evBare.Result.SilentRetry || evBare.Result.Retryable {
		t.Fatalf("expected bare HTTP 403 result to set SilentRetry only, got %+v", evBare.Result)
	}
	if evBare.Result.Detail != agyVerificationRequiredMsg {
		t.Fatalf("detail = %q, want %q", evBare.Result.Detail, agyVerificationRequiredMsg)
	}

	evURL, err := dec.Decode(json.RawMessage(`{"event":"result","result":{"conversation_id":"c2","status":"FAILED","error":"Verification Required: https://accounts.google.com/verify"}}`))
	if err != nil {
		t.Fatal(err)
	}
	if evURL.Result == nil || evURL.Result.State != domain.Failed || evURL.Result.SilentRetry || evURL.Result.Retryable {
		t.Fatalf("verification error with explicit URL must not silent-retry, got %+v", evURL.Result)
	}
}
