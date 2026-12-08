package ui

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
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

func TestSandboxSelectedCardSurface(t *testing.T) {
	for _, theme := range []string{"spring-missive", "nebula", "graphite"} {
		for _, mode := range []string{"light", "dark"} {
			t.Run(theme+"/"+mode, func(t *testing.T) {
				s := demoDesktop()
				s.prefs.Theme, s.prefs.Appearance, s.prefs.Language = theme, mode, "zh-Hans"
				s.openSettings(settingsTabSandbox, "")
				tt := ui.NewTester(s.view, 1360, 1000)
				prefs := ui.Preferences{ReduceMotion: true, TextScale: 1}
				tt.SetPreferences(prefs)
				tt.Advance(350 * time.Millisecond)
				check := func(label string) ui.Rect {
					t.Helper()
					card, ok := tt.AccessByRole(ui.RoleButton, label)
					if !ok || !card.Selected || card.Disabled || card.Bounds.Empty() {
						t.Fatalf("selected sandbox card %q = %+v", label, card)
					}
					r, img := card.Bounds, tt.Image()
					for _, x := range []float32{0.12, 0.51, 0.9} {
						bg := img.RGBAAt(int(r.X+r.W*x), int(r.Y+r.H*0.72))
						// Design §4.2 uses a neutral glass base with a low-chroma tint.
						spread := int(max(bg.R, bg.G, bg.B)) - int(min(bg.R, bg.G, bg.B))
						if spread > 58 || contrastRatio(s.palPeek().TextMuted, style.RGB(bg.R, bg.G, bg.B)) < 4.5 {
							t.Fatalf("selected %q at x=%.2f renders %v", label, x, bg)
						}
					}
					return r
				}
				host := "不隔离（宿主机）"
				r := check(host)
				saveShotIfRequested(t, "sandbox-selection-"+theme+"-"+mode, tt.Image())
				tt.MoveTo(r.Center())
				tt.PressButton(r.Center(), 1, 1)
				tt.Frame()
				check(host)
				tt.ReleaseButton(r.Center(), 1)
				// Exercise switching even on machines with only the host backend installed.
				caps := s.sandboxUI.caps
				caps.Backends = slices.Clone(caps.Backends)
				target := &caps.Backends[1]
				target.Available, target.Implemented = true, true
				label := firstNonEmptyStr(target.NameZH, target.Name)
				s.applySandboxCaps(caps)
				s.bumpSandboxUI()
				tt.Frame()
				if err := tt.Click(label); err != nil {
					t.Fatal(err)
				}
				tt.Advance(300 * time.Millisecond)
				check(label)
				prefs.ReduceTransparency = true
				tt.SetPreferences(prefs)
				tt.Frame()
				check(label)
			})
		}
	}
}

func TestSandboxLegacyDaemonAndRestartControls(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.ctx = t.Context()
	s.client = ipc.Client{DataDir: t.TempDir()}
	s.writes = make(chan func(context.Context), 8)
	s.daemonRestartRequests = make(chan app.PrepareRestartParams, 1)
	s.postOverride = func(f func()) { f() }
	s.setConnected(true)
	s.setSettingsTab(settingsTabSandbox)
	s.setSettingsOpen(true)
	ln, err := ipc.Listen(s.client.DataDir)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var upgraded atomic.Bool
	go ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
		if upgraded.Load() && req.Method == "sandbox.config.get" {
			return sandboxDemoCaps(), nil
		}
		return nil, fmt.Errorf("%w: unknown method %q", domain.ErrInvalid, req.Method)
	})
	s.loadSandboxConfig(false)
	(<-s.writes)(ctx)
	tt := ui.NewTester(s.view, 1280, 980)
	tt.Advance(350 * time.Millisecond)
	if !s.sandboxUI.unsupported || tt.HasExactText(s.tr("Not found")) || tt.HasExactText("Bubblewrap") {
		t.Fatal("legacy daemon displayed fabricated backend availability")
	}
	if err := tt.Click(s.tr("Restart and update daemon")); err != nil {
		t.Fatal(err)
	}
	if req := <-s.daemonRestartRequests; req.Force {
		t.Fatal("first click forced a restart")
	}
	s.finishDaemonRestart(&app.DaemonBusyError{Info: app.ConnectInfo{BuildID: "previous", ActiveTerminals: 2}})
	if !s.needsConfirm || !strings.Contains(s.confirmLabel, "2 个终端") || len(s.daemonRestartRequests) != 0 {
		t.Fatalf("busy restart confirmation = %q", s.confirmLabel)
	}
	tt.Advance(350 * time.Millisecond)
	if err := tt.Click(s.tr("Restart now")); err != nil {
		t.Fatal(err)
	}
	if req := <-s.daemonRestartRequests; !req.Force || req.BuildID != "previous" {
		t.Fatal("explicit confirmation did not request restart")
	}
	s.finishDaemonRestart(nil)
	upgraded.Store(true)
	s.resetSandboxConnection()
	(<-s.writes)(ctx)
	tt.Advance(350 * time.Millisecond)
	if s.sandboxUI.unsupported || !s.sandboxUI.loaded || !tt.HasExactText("Bubblewrap") {
		t.Fatal("the open sandbox page did not reload after reconnection")
	}
}
