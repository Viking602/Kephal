package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

func sandboxDemoCaps() domain.SandboxCapabilities {
	return domain.SandboxCapabilities{
		Config: domain.SandboxConfig{Backend: domain.SandboxNone},
		Backends: []domain.SandboxBackendOption{
			{ID: domain.SandboxNone, Name: "None (host)", NameZH: "不隔离（宿主机）", Kind: "none", Available: true, Implemented: true},
			{ID: domain.SandboxBwrap, Name: "Bubblewrap", Kind: "namespace", Available: true, Implemented: true, Path: "/usr/bin/bwrap", Version: "0.11.0"},
			{ID: domain.SandboxFirejail, Name: "Firejail", Kind: "namespace", Implemented: true, Reason: "firejail not found on PATH"},
			{ID: domain.SandboxPodman, Name: "Podman", Kind: "container", Available: true, Implemented: true, Path: "/usr/bin/podman"},
		},
		PolicyPreview: "bwrap --ro-bind / / --tmpfs /home/u",
	}
}

// The Sandbox tab lists detected backends like the terminal-host picker, picks
// one optimistically, discloses the container image only for container
// backends, and renders in both languages.
func TestSettingsSandboxPagePickerAndDisclosure(t *testing.T) {
	for _, lang := range []string{"en", "zh-Hans"} {
		s := demoDesktop()
		s.prefs.Language = lang
		s.openSettings(settingsTabSandbox, "")
		s.sandboxUI = sandboxSettingsUIState{caps: sandboxDemoCaps(), draft: domain.SandboxConfig{Backend: domain.SandboxNone}, loaded: true}
		tt := ui.NewTester(s.view, 1280, 1400)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{s.tr("Isolation backend"), "Bubblewrap", "/usr/bin/bwrap", "firejail not found on PATH", s.tr("Test sandbox"), s.tr("Network access"), "bwrap --ro-bind / / --tmpfs /home/u"} {
			if lang == "zh-Hans" && want == "firejail not found on PATH" {
				continue
			}
			if !tt.HasText(want) {
				t.Fatalf("lang=%s missing %q, texts=%v", lang, want, tt.Texts())
			}
		}
		if tt.HasText(domain.DefaultSandboxImage) {
			t.Fatalf("container image field must stay folded for non-container backends")
		}
		if err := tt.Click("Bubblewrap"); err != nil {
			t.Fatal(err)
		}
		tt.Frame()
		if got := s.runtimeSettings.Sandbox.Backend; got != domain.SandboxBwrap {
			t.Fatalf("picking a card must save optimistically, got %q", got)
		}
		if label := domain.SandboxBackendLabel(domain.SandboxBwrap); s.sandboxNavBadge() != label || !tt.HasExactText(label) {
			t.Fatalf("expected the nav badge %q after selecting Bubblewrap, got %q", label, s.sandboxNavBadge())
		}
		// Unavailable backends are not selectable.
		firejail, ok := tt.AccessByRole(ui.RoleButton, "Firejail")
		if !ok || !firejail.Disabled || firejail.Bounds.Empty() {
			t.Fatalf("expected a visible disabled Firejail card, got %+v", firejail)
		}
		tt.ClickAt(firejail.Bounds.Center())
		if s.runtimeSettings.Sandbox.Backend != domain.SandboxBwrap {
			t.Fatalf("unavailable backend became selected")
		}
		if err := tt.Click("Podman"); err != nil {
			t.Fatal(err)
		}
		tt.Advance(300 * time.Millisecond)
		tt.Frame()
		if !tt.HasText(s.tr("Container image (DAG nodes may override it with sandbox_cfg.image)")) {
			t.Fatalf("lang=%s container image disclosure did not open", lang)
		}
	}
}

func TestDAGIsolationChipLabels(t *testing.T) {
	if l, w := dagIsolationChip("sandboxed:bwrap", false); w || l == "" {
		t.Fatalf("sandboxed = %q %v", l, w)
	}
	if l, w := dagIsolationChip("degraded", true); !w || l != "隔离降级" {
		t.Fatalf("degraded = %q %v", l, w)
	}
	if l, _ := dagIsolationChip("standard", false); l != "" {
		t.Fatalf("standard should hide the chip, got %q", l)
	}
}
