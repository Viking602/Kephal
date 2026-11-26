package ui

import (
	"strings"
	"testing"

	"vortex/internal/domain"
)

func TestClassifyComputerMCPTool(t *testing.T) {
	d := &desktop{prefs: prefs{Language: "zh"}}

	// 1. list_tools
	listEntry := domain.Entry{
		Kind:   "tool",
		Title:  "mcp__vortex_computer__list_tools",
		Text:   `{"names":["list_windows","click"]}`,
		Status: "completed",
	}
	pt := d.classifyToolEntry(listEntry)
	if pt.Category != toolCatMCP || !strings.Contains(pt.Label, "查询桌面能力") {
		t.Fatalf("unexpected list_tools classification: %+v", pt)
	}

	// 2. call_tool get_window_state with managed screenshot_out_file
	shotEntry := domain.Entry{
		Kind:   "tool",
		Title:  "mcp__vortex_computer__call_tool",
		Text:   `{"name":"get_window_state","args":{"pid":42,"window_id":7,"app_name":"Finder"},"screenshot_out_file":"/tmp/vortex/artifacts/cua/t1/window-1.png"}`,
		Status: "completed",
	}
	pt2 := d.classifyToolEntry(shotEntry)
	if pt2.Category != toolCatMCP || pt2.FileKey != "/tmp/vortex/artifacts/cua/t1/window-1.png" {
		t.Fatalf("expected screenshot_out_file extracted into FileKey, got %+v", pt2)
	}
	if !strings.Contains(pt2.Label, "观察界面") || !strings.Contains(pt2.Object, "get_window_state") {
		t.Fatalf("unexpected get_window_state label/object: label=%q obj=%q", pt2.Label, pt2.Object)
	}

	// 3. English mode click
	d.prefs.Language = "en"
	clickEntry := domain.Entry{
		Kind:   "tool",
		Title:  "vortex_computer · call_tool",
		Text:   `{"name":"click","args":{"pid":10,"window_id":3}}`,
		Status: "running",
	}
	pt3 := d.classifyToolEntry(clickEntry)
	if pt3.VerbRunning != "Controlling UI" || !strings.Contains(pt3.Label, "Controlled UI") || !strings.Contains(pt3.Object, "click") {
		t.Fatalf("unexpected English click classification: label=%q obj=%q verbRun=%q", pt3.Label, pt3.Object, pt3.VerbRunning)
	}
}
