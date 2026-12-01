package ui

import (
	"strings"
	"testing"

	"kephal/internal/domain"
)

func TestPiBrandIdentityAndModelLogos(t *testing.T) {
	if !hasBrandLogo("pi") {
		t.Fatalf("expected Pi to have a built-in brand logo")
	}
	if svg := aiBrandSVG("pi", false); svg == nil {
		t.Fatalf("expected non-nil Pi brand SVG")
	}
	darkSpec := agentColors("pi", true)
	lightSpec := agentColors("pi", false)
	if darkSpec.Hue != 288 || lightSpec.Hue != 288 {
		t.Fatalf("unexpected Pi hue: dark=%d light=%d", darkSpec.Hue, lightSpec.Hue)
	}
	pr := orbPresetForAgent("pi")
	if pr.ID != "pi" || pr.Logo != "pi" {
		t.Fatalf("unexpected Pi orb preset: %+v", pr)
	}

	cases := map[string]string{
		"anthropic/claude-sonnet-4-5":   "claude",
		"openai/gpt-5":                  "openai",
		"google/gemini-2.5-pro":         "gemini",
		"deepseek/deepseek-reasoner":    "deepseek",
		"xai/grok-4":                    "grok",
		"custom/my-local-model":         "pi",
		"magpie/anthropic/claude-opus-4-6": "claude",
		"magpie/openai/gpt-5.4":            "openai",
		"magpie/group/daily-coding":        "magpie",
	}
	for modelID, want := range cases {
		if got := modelBrandSlug("pi", modelID); got != want {
			t.Fatalf("modelBrandSlug(pi, %q) = %q, want %q", modelID, got, want)
		}
	}
	if !hasBrandLogo("magpie") {
		t.Fatalf("expected Magpie to have a built-in brand logo")
	}
}

func TestPiToolClassificationAndEditDiff(t *testing.T) {
	d := &desktop{}

	// Pi multi-edit payload using `edits: [{oldText, newText}]`.
	editEntry := domain.Entry{
		ID:     "tool-edit-1",
		Kind:   "tool",
		Title:  "edit",
		Status: "completed",
		Text:   `{"path":"internal/runtime/pi/pi.go","edits":[{"oldText":"lineA\nlineB","newText":"lineA\nlineB2\nlineC"}]}` + "\nSuccessfully edited file.",
	}
	pt := d.classifyToolEntryUncached(editEntry, domain.Completed, false)
	if pt.Category != toolCatEdit {
		t.Fatalf("expected Pi edit tool to classify as toolCatEdit, got %v", pt.Category)
	}
	if pt.Added != 2 || pt.Removed != 1 {
		t.Fatalf("expected +2/-1 diff stats for Pi edit, got +%d/-%d", pt.Added, pt.Removed)
	}
	diff, ok := formatJSONEditAsDiff(editEntry.Text)
	if !ok || !strings.Contains(diff, "-lineB") || !strings.Contains(diff, "+lineB2") || !strings.Contains(diff, "+lineC") {
		t.Fatalf("unexpected formatted Pi diff (ok=%v):\n%s", ok, diff)
	}

	// Pi Windows powershell built-in tool.
	psEntry := domain.Entry{
		ID:     "tool-ps-1",
		Kind:   "tool",
		Title:  "powershell",
		Status: "completed",
		Text:   `{"command":"go test ./internal/runtime/pi/..."}` + "\nok kephal/internal/runtime/pi",
	}
	ptPS := d.classifyToolEntryUncached(psEntry, domain.Completed, false)
	if ptPS.Category != toolCatTest {
		t.Fatalf("expected Pi powershell go test to classify as toolCatTest, got %v", ptPS.Category)
	}

	// Pi `find` and `ls` built-in exploration tools.
	for _, toolName := range []string{"find", "ls"} {
		e := domain.Entry{
			ID:     "tool-" + toolName,
			Kind:   "tool",
			Title:  toolName,
			Status: "completed",
			Text:   `{"path":"internal/runtime/pi"}` + "\npi.go\nturn.go",
		}
		got := d.classifyToolEntryUncached(e, domain.Completed, false)
		if got.Category != toolCatList || !got.IsExplore {
			t.Fatalf("expected Pi %s tool to classify as toolCatList/explore, got %+v", toolName, got)
		}
	}
}
