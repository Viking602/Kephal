package agy

import (
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestACPUpdateStepsToolAndRealtimeDataFlows(t *testing.T) {
	sink := newRecordingSink()
	turn := newACPTurn(&acpConn{}, agent.Spec{
		Thread: domain.Thread{ID: "thr-agy-steps", Model: "gemini-4-neon"},
	}, sink)
	turn.model = "gemini-4-neon"

	// 1. AGY calls update_steps as a tool_call (with rawInput matching real AGY output: 1 done + 2 parallel in_progress).
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call",
		"toolCallId": "call_steps_1",
		"name": "update_steps",
		"kind": "other",
		"title": "update_steps",
		"status": "in_progress",
		"rawInput": {
			"steps": [
				{"status":"done","title":"核对线上scheduler服务地址与任务注册状态"},
				{"status":"in_progress","title":"触发云上资源同步定时任务并核验执行结果"},
				{"status":"in_progress","title":"触发虚拟机监控采集定时任务并核验结果"}
			]
		}
	}`))
	// Subsequent tool_call_update completing update_steps must NOT leak a noisy Kind="tool" entry.
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call_update",
		"toolCallId": "call_steps_1",
		"status": "completed",
		"rawOutput": {"output": "OK"}
	}`))

	// 2. Mode switch event during the turn surfaces as a timeline event.
	turn.update(json.RawMessage(`{"sessionUpdate":"current_mode_update","currentModeId":"plan"}`))

	// 3. Live usage_update emits context usage immediately during the turn (without waiting for finish).
	turn.update(json.RawMessage(`{"sessionUpdate":"usage_update","used":42000,"size":1048576}`))

	_, byID := sink.entries()
	if _, leaked := byID["call_steps_1"]; leaked {
		t.Fatalf("update_steps tool call must be routed to Kind=plan, not leaked as Kind=tool: %+v", byID["call_steps_1"])
	}
	planEntry, ok := byID["agy-plan"]
	if !ok || planEntry.Kind != "plan" || planEntry.Status != "inProgress" {
		t.Fatalf("expected agy-plan Kind=plan Status=inProgress, got %+v", planEntry)
	}
	for _, want := range []string{
		`"step":"核对线上scheduler服务地址与任务注册状态","status":"completed"`,
		`"step":"触发云上资源同步定时任务并核验执行结果","status":"inProgress"`,
		`"step":"触发虚拟机监控采集定时任务并核验结果","status":"inProgress"`,
	} {
		if !strings.Contains(planEntry.Text, want) {
			t.Fatalf("plan JSON missing %s, got: %s", want, planEntry.Text)
		}
	}
	if ev, ok := byID["agy-mode-plan"]; !ok || ev.Kind != "event" || ev.Title != "mode" {
		t.Fatalf("expected mode switch event, got %+v", ev)
	}
	usageEntry, ok := byID["usage"]
	if !ok || !strings.Contains(usageEntry.Text, "42000") {
		t.Fatalf("expected live usage update during turn, got %+v", usageEntry)
	}

	// 4. Final ACP plan update with all steps "done" / "skipped" transitions plan status to completed.
	turn.update(json.RawMessage(`{
		"sessionUpdate": "plan",
		"entries": [
			{"content":"核对线上scheduler服务地址与任务注册状态","status":"done"},
			{"content":"触发云上资源同步定时任务并核验执行结果","status":"done"},
			{"content":"触发虚拟机监控采集定时任务并核验结果","status":"skipped"}
		]
	}`))
	_, byID = sink.entries()
	if byID["agy-plan"].Status != "completed" {
		t.Fatalf("expected completed plan status when all steps are done/skipped, got %+v", byID["agy-plan"])
	}
}

func TestStreamJSONUpdateStepsToolDecodesToPlan(t *testing.T) {
	dec := (Codec{}).NewDecoder()
	ev, err := dec.Decode(json.RawMessage(`{
		"event": "step_update",
		"conversation_id": "conv-1",
		"step_update": {
			"step_index": 3,
			"step_type": "tool",
			"state": "DONE",
			"tool_name": "update_steps",
			"tool_info": {
				"name": "update_steps",
				"parameters": {
					"steps": [
						{"status":"done","title":"检查环境"},
						{"status":"in_progress","title":"执行任务"}
					]
				}
			}
		}
	}`))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if len(ev.Updates) != 1 || ev.Updates[0].Kind != "plan" || ev.Updates[0].ID != "agy-plan" || ev.Updates[0].Status != "inProgress" {
		t.Fatalf("expected single Kind=plan update from stream-json update_steps, got %+v", ev.Updates)
	}
}
