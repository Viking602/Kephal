package runtime

import (
	"testing"

	"github.com/MoeForge/moego/json"
)

func TestDecodeStepsPlanCrossAgentFormats(t *testing.T) {
	// 1. AGY update_steps object payload with parallel in_progress steps
	agyObj := json.RawMessage(`{"steps":[` +
		`{"status":"done","title":"核对线上scheduler服务地址与任务注册状态"},` +
		`{"status":"in_progress","title":"触发云上资源同步定时任务并核验执行结果"},` +
		`{"status":"in_progress","title":"触发虚拟机监控采集定时任务并核验结果"}]}`)
	text, status, ok := DecodeStepsPlan(agyObj)
	if !ok || status != "inProgress" {
		t.Fatalf("DecodeStepsPlan(AGY obj) ok=%v status=%q text=%s", ok, status, text)
	}
	var decoded struct {
		Steps []PlanStep `json:"steps"`
	}
	if err := json.Unmarshal([]byte(text), &decoded); err != nil || len(decoded.Steps) != 3 {
		t.Fatalf("unexpected decoded steps: err=%v steps=%+v", err, decoded.Steps)
	}
	if decoded.Steps[0].Status != "completed" || decoded.Steps[1].Status != "inProgress" || decoded.Steps[2].Status != "inProgress" {
		t.Fatalf("unexpected normalized statuses: %+v", decoded.Steps)
	}

	// 2. Bare array format (direct steps list)
	bareArr := json.RawMessage(`[{"status":"done","title":"Step A"},{"status":"skipped","title":"Step B"}]`)
	_, status, ok = DecodeStepsPlan(bareArr)
	if !ok || status != "completed" {
		t.Fatalf("bare array done+skipped should resolve to completed, got ok=%v status=%q", ok, status)
	}

	// 3. ACP plan entries with failed step
	acpPlan := json.RawMessage(`{"sessionUpdate":"plan","entries":[{"content":"Build","status":"done"},{"content":"Test","status":"failed"}]}`)
	text, status, ok = DecodeStepsPlan(acpPlan)
	if !ok || status != "failed" {
		t.Fatalf("ACP plan with failed terminal step should resolve to failed, got ok=%v status=%q text=%s", ok, status, text)
	}

	// 4. Claude TodoWrite payload
	claudeTodo := json.RawMessage(`{"todos":[{"content":"Inspect","status":"completed"},{"content":"Patch","activeForm":"Patching","status":"in_progress"}]}`)
	text, status, ok = DecodeStepsPlan(claudeTodo)
	if !ok || status != "inProgress" {
		t.Fatalf("Claude TodoWrite decode failed: ok=%v status=%q text=%s", ok, status, text)
	}

	// 5. Codex plan payload with explanation
	codexPlan := json.RawMessage(`{"explanation":"Two stages","plan":[{"step":"Audit","status":"completed"},{"step":"Verify","status":"completed"}]}`)
	text, status, ok = DecodeStepsPlan(codexPlan)
	if !ok || status != "completed" {
		t.Fatalf("Codex plan decode failed: ok=%v status=%q text=%s", ok, status, text)
	}

	// 6. DimAgent todo_write payload using `items` + `priority`
	dimItems := json.RawMessage(`{"items":[{"id":"t1","content":"Parse todo_write","status":"completed","priority":"high"},{"id":"t2","content":"Emit dim-plan","status":"in_progress","priority":"medium"}]}`)
	text, status, ok = DecodeStepsPlan(dimItems)
	if !ok || status != "inProgress" {
		t.Fatalf("DimAgent items decode failed: ok=%v status=%q text=%s", ok, status, text)
	}
	var dimDecoded struct {
		Steps []PlanStep `json:"steps"`
	}
	if err := json.Unmarshal([]byte(text), &dimDecoded); err != nil || len(dimDecoded.Steps) != 2 {
		t.Fatalf("unexpected dim decoded steps: err=%v steps=%+v", err, dimDecoded.Steps)
	}
	if dimDecoded.Steps[0].Priority != "high" || dimDecoded.Steps[1].Status != "inProgress" || dimDecoded.Steps[1].Priority != "medium" {
		t.Fatalf("unexpected dim decoded fields: %+v", dimDecoded.Steps)
	}

	// 7. Namespaced plan/todo tool name normalization
	for _, name := range []string{"TodoWrite", "todo_write", "todowrite", "builtin:todo_write", "mcp__dim__TodoWrite", "dim/update_plan"} {
		if !IsPlanToolName(name) {
			t.Fatalf("expected IsPlanToolName(%q) == true", name)
		}
	}
	if IsPlanToolName("ask_user") || IsPlanToolName("shell") {
		t.Fatal("non-plan tool names must return false")
	}
}
