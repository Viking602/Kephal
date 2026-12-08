package ui

import (
	"errors"
	"fmt"
	"maps"
	"path/filepath"
	"slices"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/sandbox"
	"kephal/internal/ui/kubai"
)

// settingsTabSandbox is the Settings tab index of the Sandbox page.
const settingsTabSandbox = 12

type sandboxSettingsUIState struct {
	rev         *ui.Signal[int]
	caps        domain.SandboxCapabilities
	draft       domain.SandboxConfig
	loaded      bool
	loading     bool
	saving      bool
	saveSeq     int
	unsupported bool
	loadError   string

	testing bool
	test    *domain.SandboxTestResult

	newBindPath   string
	newBindAccess string
	newProjPath   string
}

func (s *desktop) sandboxRevision() *ui.Signal[int] {
	if s.sandboxUI.rev == nil {
		s.sandboxUI.rev = ui.NewSignal(0)
	}
	return s.sandboxUI.rev
}

func (s *desktop) bumpSandboxUI() {
	rev := s.sandboxRevision()
	rev.Set(rev.Peek() + 1)
}

// sandboxNavBadge shows the global backend beside the settings tab.
func (s *desktop) sandboxNavBadge() string {
	return s.activeSandboxBadge("")
}

// activeSandboxBadge reports the effective backend for a launch in dir.
func (s *desktop) activeSandboxBadge(dir string) string {
	_ = s.rxInit().settingsRev.Get()
	b := s.runtimeSettings.Sandbox.EffectiveBackend(dir)
	if b == domain.SandboxNone {
		return ""
	}
	return domain.SandboxBackendLabel(b)
}

func (s *desktop) resetSandboxConnection() {
	old := s.sandboxUI
	s.sandboxUI = sandboxSettingsUIState{rev: old.rev, saveSeq: old.saveSeq + 1}
	s.bumpSandboxUI()
	if s.settings && s.settingsTab == settingsTabSandbox {
		s.loadSandboxConfig(false)
	}
}

func (s *desktop) applySandboxCaps(out domain.SandboxCapabilities) {
	out.Config = domain.NormalizeSandboxConfig(out.Config)
	s.sandboxUI.caps = out
	s.sandboxUI.draft = out.Config
	s.runtimeSettings.Sandbox = out.Config.Clone()
	s.settingsDraft.Sandbox = out.Config.Clone()
	s.bumpSettings()
}

func (s *desktop) loadSandboxConfig(force bool) {
	state := &s.sandboxUI
	if state.loading || state.saving || (state.loaded && !force) {
		return
	}
	if s.writes == nil {
		cfg := domain.NormalizeSandboxConfig(s.runtimeSettings.Sandbox)
		state.caps = domain.SandboxCapabilities{Config: cfg, Backends: sandbox.Detect(cfg)}
		state.draft, state.loaded = cfg, true
		s.bumpSandboxUI()
		return
	}
	if !s.connected {
		return
	}
	state.loading = true
	state.loadError = ""
	seq := state.saveSeq
	s.bumpSandboxUI()
	var out domain.SandboxCapabilities
	s.callQuiet("sandbox.config.get", app.SandboxConfigGetParams{}, &out, func(err error) {
		if seq != state.saveSeq {
			return
		}
		state.loading = false
		state.loaded = err == nil
		state.unsupported = false
		defer s.bumpSandboxUI()
		if err != nil {
			var rpcErr *ipc.Error
			state.unsupported = errors.As(err, &rpcErr) && rpcErr.Code == "invalid" && strings.HasSuffix(rpcErr.Message, `unknown method "sandbox.config.get"`)
			if !state.unsupported {
				state.loadError = err.Error()
			}
			return
		}
		s.applySandboxCaps(out)
		if force {
			s.pushSaveToast(s.tr("Rescanned sandbox backends"))
		}
	})
}

func (s *desktop) saveSandboxConfig(next domain.SandboxConfig) {
	state := &s.sandboxUI
	if s.writes != nil && (!s.connected || !state.loaded) {
		return
	}
	clean := domain.NormalizeSandboxConfig(next)
	state.saveSeq++
	seq := state.saveSeq
	state.loading = false
	state.draft = clean
	state.caps.Config = clean
	state.test = nil
	state.testing = false
	s.runtimeSettings.Sandbox = clean.Clone()
	s.settingsDraft.Sandbox = clean.Clone()
	s.bumpSettings()

	toast := s.tr("Saved sandbox settings")
	if s.writes == nil || !s.connected {
		state.saving = false
		state.caps.PolicyPreview = ""
		s.bumpSandboxUI()
		s.pushSaveToast(toast)
		return
	}
	state.saving = true
	s.bumpSandboxUI()
	var out domain.SandboxCapabilities
	s.callQuiet("sandbox.config.save", clean, &out, func(err error) {
		if seq != state.saveSeq {
			return
		}
		state.saving = false
		defer s.bumpSandboxUI()
		if err != nil {
			s.pushErrorToast(err.Error())
			s.loadSandboxConfig(true)
			return
		}
		state.loaded = true
		s.applySandboxCaps(out)
		s.pushSaveToast(toast)
	})
}

func (s *desktop) runSandboxTest() {
	state := &s.sandboxUI
	if state.testing || (s.writes != nil && !state.loaded) {
		return
	}
	draft := state.draft.Clone()
	if s.writes == nil || !s.connected {
		state.test = &domain.SandboxTestResult{Backend: draft.Backend, Error: s.tr("Connect to the Kephal daemon to run the sandbox test.")}
		s.bumpSandboxUI()
		return
	}
	state.testing = true
	state.test = nil
	seq := state.saveSeq
	s.bumpSandboxUI()
	var out domain.SandboxTestResult
	s.callQuiet("sandbox.test", draft, &out, func(err error) {
		if seq != state.saveSeq {
			return
		}
		state.testing = false
		defer s.bumpSandboxUI()
		if err != nil {
			out = domain.SandboxTestResult{Backend: draft.Backend, Error: err.Error()}
		}
		state.test = &out
	})
}

func (s *desktop) settingsSandboxPage(narrow func() bool) {
	state := &s.sandboxUI
	rev := s.sandboxRevision()
	s.settingsPageHeaderReactive(s.trSig("Sandbox"),
		s.trSig("Run agents, CLI tabs and DAG nodes inside an OS-level sandbox. The project stays writable; the rest of your home is hidden."),
		func() {
			settingsGlassButton(s.pal, "sandbox-refresh-btn", s.trSig("Rescan"), kubai.RefreshCw(), false,
				func() bool { _ = rev.Get(); return state.saving || state.loading }, func() bool { return s.writes != nil && !s.rxInit().connected.Get() }, func() { s.loadSandboxConfig(true) })
		})

	ui.Show(func() bool {
		_ = rev.Get()
		return (s.writes == nil || s.rxInit().connected.Get()) && state.loaded
	}, func() {
		s.sandboxControls(narrow)
	}, func() {
		s.settingsFlatGroupReactive(s.trSig("Isolation backend"), func() {
			message := func() string {
				_ = rev.Get()
				_ = s.rxInit().language.Get()
				switch {
				case !s.rxInit().connected.Get():
					return s.tr("Connect to the daemon to load sandbox settings.")
				case state.unsupported:
					return s.tr("This daemon does not support sandbox settings. Update it to load the available backends.")
				case state.loadError != "":
					return state.loadError
				default:
					return s.tr("Detecting sandbox backends…")
				}
			}
			s.settingsFlatRowReactive(message, nil, nil, func() {
				ui.Show(func() bool { _ = rev.Get(); return state.unsupported }, func() {
					s.daemonRestartButton("sandbox-restart-daemon")
				})
			})
		})
	})
}

func (s *desktop) sandboxControls(narrow func() bool) {
	state := &s.sandboxUI
	rev := s.sandboxRevision()
	draft := func() domain.SandboxConfig {
		_ = rev.Get()
		return state.draft
	}
	backends := ui.NewMemoFunc(func() []domain.SandboxBackendOption {
		_ = rev.Get()
		return state.caps.Backends
	}, slices.Equal)
	image := ui.NewSignal(state.draft.ContainerImage)
	ui.Watch(func() string { return draft().ContainerImage }, func(value, _ string) {
		image.Set(value)
	})
	tr := style.Dynamic(func() style.Attr { return uiMotionTransition(s.pal(), s.reduceMotion()) })
	isSaving := func() bool {
		_ = rev.Get()
		return state.saving
	}

	const cardH float32 = 108
	s.settingsFlatGroupReactive(s.trSig("Isolation backend"), func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
			ui.Dynamic(func() {
				opts := backends.Get()
				cols := 2
				if narrow != nil && narrow() {
					cols = 1
				}
				settingsPickerCardGrid(len(opts), cols, cardH, func(i int) {
					opt := opts[i]
					s.sandboxBackendCard(opt, func() bool { return draft().Backend == opt.ID }, cardH, tr)
				})
			})
			s.cliAnimatedDisclosure("sandbox-image-fold", func() bool { return domain.SandboxIsContainer(draft().Backend) }, func() {
				ui.Column().Style(style.Width(style.Fill), style.Padding(12, 14), style.Gap(8), style.Radius(radiusCard),
					style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(settingsGlassTint(p, 0.36, 0.30)), style.BorderColor(p.BorderSubtle))
					}),
				).Children(func() {
					ui.Text(s.trSig("Container image (DAG nodes may override it with sandbox_cfg.image)")).
						Style(style.FontSize(12), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Text }))
					s.cliStyledTextField("sandbox-image-in", image, func() string { return domain.DefaultSandboxImage }, func(value string) {
						state.draft.ContainerImage = value
					})
					ui.Text(s.trSig("The agent CLI must be runnable inside the image; /nix is mounted read-only when present.")).
						Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextMuted }))
					ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
						lobeBtn(s.pal, "sandbox-image-save", s.trSig("Save & Apply"), btnOpts{
							Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Check(), LoadingFn: isSaving,
						}).OnClick(func() { s.saveSandboxConfig(state.draft) })
					})
				})
			})
		})
	})

	s.settingsFlatGroupReactive(s.trSig("Policy"), func() {
		s.settingsFlatRowReactive(s.trSig("Network access"),
			s.trSig("Off isolates the network namespace: agents then cannot reach model APIs, so use it for DAG shell nodes and offline tools."),
			func() bool { return true }, func() {
				nebulaToggleSwitch(s.pal, "sandbox-net-switch", s.trSig("Network access"), func() bool { return draft().NetworkEnabled() }, false, func(next bool) {
					d := state.draft
					d.Network = &next
					s.saveSandboxConfig(d)
				})
			})
		s.settingsFlatRowReactive(s.trSig("Expose SSH agent"),
			s.trSig("Bind $SSH_AUTH_SOCK so git over SSH works inside the sandbox."),
			func() bool { return true }, func() {
				nebulaToggleSwitch(s.pal, "sandbox-ssh-switch", s.trSig("Expose SSH agent"), func() bool { return draft().SSHAgent }, false, func(next bool) {
					d := state.draft
					d.SSHAgent = next
					s.saveSandboxConfig(d)
				})
			})
		s.settingsFlatRowReactive(s.trSig("GPU passthrough"),
			s.trSig("Pass /dev/dri and NVIDIA devices to every launch (DAG nodes with gpu: true always get them)."),
			nil, func() {
				nebulaToggleSwitch(s.pal, "sandbox-gpu-switch", s.trSig("GPU passthrough"), func() bool { return draft().GPU }, false, func(next bool) {
					d := state.draft
					d.GPU = next
					s.saveSandboxConfig(d)
				})
			})
	})

	s.sandboxExtraPaths(draft, tr)
	s.sandboxProjectOverrides(draft, backends.Get, tr)
	s.settingsFlatGroupReactive(s.trSig("Effective policy"), func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
			policy := func() string {
				_ = rev.Get()
				if preview := strings.TrimSpace(state.caps.PolicyPreview); preview != "" {
					return preview
				}
				_ = s.rxInit().language.Get()
				return s.tr("Policy preview appears after the daemon applies the settings.")
			}
			ui.Box().Key("sandbox-preview-box").Style(
				style.Width(style.Fill), style.Padding(10, 12), style.Radius(radiusControl), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(settingsGlassTint(p, 0.34, 0.28)), style.BorderColor(p.BorderSubtle))
				}), tr,
			).Children(func() {
				ui.Text(policy).Key("sandbox-policy-preview").Style(style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11.5), style.LineHeight(1.5), style.TextColor(func() style.Color { return s.pal().Text })).Selectable()
			})
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
				settingsGlassButton(s.pal, "sandbox-reset-btn", s.trSig("Reset to None (host)"), kubai.RotateCcw(), false, false, false, func() {
					d := state.draft
					d.Backend = domain.SandboxNone
					s.saveSandboxConfig(d)
				})
				ui.Spacer()
				lobeBtn(s.pal, "sandbox-test-btn", s.trSig("Test sandbox"), btnOpts{
					Variant: action.Primary, Size: ltheme.Small, Icon: kubai.FlaskConical(),
					LoadingFn: func() bool { _ = rev.Get(); return state.testing },
				}).OnClick(s.runSandboxTest)
			})
			result := func() *domain.SandboxTestResult { _ = rev.Get(); return state.test }
			s.cliAnimatedDisclosure("sandbox-test-fold", func() bool { return result() != nil }, func() {
				ui.DynamicOn(result, func(res *domain.SandboxTestResult) {
					if res != nil {
						s.sandboxTestResultPanel(*res, tr)
					}
				})
			})
		})
	})
}

func (s *desktop) sandboxBackendCard(o domain.SandboxBackendOption, selected func() bool, cardH float32, tr style.Attr) {
	reason := o.Reason
	icon := kubai.ShieldCheck()
	switch o.Kind {
	case "none":
		icon = kubai.ShieldOff()
	case "container":
		icon = kubai.Box()
	case "vm":
		icon = kubai.Monitor()
	case "lsm":
		icon = kubai.Lock()
	}
	meta := o.Path
	if o.Version != "" {
		meta = strings.TrimSpace(o.Version + "  " + o.Path)
	}
	metaLabel := func() string { return meta }
	if !o.Available && (reason != "" || o.ReasonZH != "") {
		metaLabel = s.trPairSig(firstNonEmptyStr(reason, meta), firstNonEmptyStr(o.ReasonZH, reason, meta))
	}
	settingsPickerOptionCard(s.pal, settingsPickerCard{
		Key: "sandbox-opt-" + o.ID, Icon: icon, Meta: metaLabel,
		Name: s.trPairSig(o.Name, firstNonEmptyStr(o.NameZH, o.Name)),
		Desc: s.trPairSig(o.Desc, firstNonEmptyStr(o.DescZH, o.Desc)),
		Badge: func(p palette) settingsPickerBadge {
			_ = s.rxInit().language.Get()
			switch {
			case o.ID == domain.SandboxNone:
				return settingsPickerBadge{s.tr("Default"), p.Accent, p.AccentSurface}
			case o.Available && !o.Implemented:
				return settingsPickerBadge{s.tr("Not supported yet"), p.TextMuted, p.Surface}
			case !o.Available && o.Path != "":
				return settingsPickerBadge{s.tr("Unavailable"), p.TextSubtle, p.Surface}
			case !o.Available:
				return settingsPickerBadge{s.tr("Not found"), p.TextSubtle, p.Surface}
			default:
				return settingsPickerBadge{s.tr("Detected"), p.Success, p.SuccessSurface}
			}
		},
		Selected: selected, Dimmed: func() bool { return !o.Selectable() && !selected() },
	}, cardH, tr, func() {
		d := s.sandboxUI.draft
		if o.Selectable() && d.Backend != o.ID {
			d.Backend = o.ID
			s.saveSandboxConfig(d)
		}
	})
}

var sandboxAccessChoices = []string{domain.SandboxAccessRO, domain.SandboxAccessRW, domain.SandboxAccessDeny}

func (s *desktop) sandboxAccessPills(key string, current func() string, onPick func(string)) {
	ui.DynamicOn(s.rxInit().language.Get, func(_ string) {
		settingsGlassSegmented(s.pal, key, []string{s.tr("Read-only"), s.tr("Read-write"), s.tr("Hidden")},
			func() int { return slices.Index(sandboxAccessChoices, current()) },
			func(i int) { onPick(sandboxAccessChoices[i]) })
	})
}

func (s *desktop) sandboxExtraPaths(draft func() domain.SandboxConfig, tr style.Attr) {
	state := &s.sandboxUI
	path := ui.NewSignal(state.newBindPath)
	access := ui.NewSignal(domain.NormalizeSandboxAccess(state.newBindAccess))
	s.settingsFlatGroupReactive(s.trSig("Extra paths"), func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(12, 16, 14, 16), style.Gap(8)).Children(func() {
			ui.Text(s.trSig("Expose more host paths (tool caches, SDKs) read-only or read-write, or hide paths with deny.")).
				Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().TextMuted }))
			ui.For(func() []domain.SandboxBind { return draft().ExtraBinds }, func(b domain.SandboxBind) string { return b.Path }, func(b domain.SandboxBind) {
				s.sandboxPathRow(b, tr)
			})
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
				ui.Box().Style(style.Grow(1), style.MinWidth(100)).Children(func() {
					s.cliStyledTextField("sandbox-bind-new", path, s.trSig("Absolute path or ~/path"), func(value string) { state.newBindPath = value })
				})
				s.sandboxAccessPills("sandbox-bind-new-acc", access.Get, func(value string) {
					state.newBindAccess = value
					access.Set(value)
				})
				lobeBtn(s.pal, "sandbox-bind-add", s.trSig("Add"), btnOpts{
					Size: ltheme.Small, Icon: kubai.Plus(), DisabledFn: func() bool { return strings.TrimSpace(path.Get()) == "" },
				}).OnClick(func() {
					if value := strings.TrimSpace(path.Peek()); value != "" {
						d := state.draft
						d.ExtraBinds = append(slices.Clone(d.ExtraBinds), domain.SandboxBind{Path: value, Access: access.Peek()})
						state.newBindPath = ""
						path.Set("")
						s.saveSandboxConfig(d)
					}
				})
			})
		})
	})
}

func (s *desktop) sandboxPathRow(bind domain.SandboxBind, tr style.Attr) {
	key := "sandbox-bind-" + domain.Digest([]byte(bind.Path))[:10]
	modify := func(access string) {
		d := s.sandboxUI.draft
		index := slices.IndexFunc(d.ExtraBinds, func(b domain.SandboxBind) bool { return b.Path == bind.Path })
		if index < 0 {
			return
		}
		d.ExtraBinds = slices.Clone(d.ExtraBinds)
		if access == "" {
			d.ExtraBinds = slices.Delete(d.ExtraBinds, index, index+1)
		} else {
			d.ExtraBinds[index].Access = access
		}
		s.saveSandboxConfig(d)
	}
	ui.Row().Key(key).Style(style.Width(style.Fill), style.MinHeight(34), style.Padding(0, 6, 0, 12),
		style.Gap(8), style.Radius(radiusControl), style.Align(style.Center), style.Wrap(true), style.BorderWidth(1), tr,
		s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(settingsGlassTint(p, 0.30, 0.24)), style.BorderColor(p.BorderSubtle))
		}),
	).Children(func() {
		s.sandboxPathText(bind.Path)
		s.sandboxAccessPills(key+"-acc", func() string { return bind.Access }, modify)
		sidebarIconBtn(s.pal, key+"-rm", s.trSig("Remove"), "", kubai.Trash2(), false, false).OnClick(func() { modify("") })
	})
}

func (s *desktop) sandboxProjectOverrides(draft func() domain.SandboxConfig, backends func() []domain.SandboxBackendOption, tr style.Attr) {
	state := &s.sandboxUI
	rx := s.rxInit()
	path := ui.NewSignal(state.newProjPath)
	keys := func() []string { return slices.Sorted(maps.Keys(draft().Projects)) }
	current := ui.NewMemo(func() string {
		_ = rx.project.Get()
		_ = rx.projects.Get()
		_ = rx.filterProject.Get()
		return strings.TrimSpace(s.projectFor(s.activeBoardProjectID()).Path)
	})
	s.settingsFlatGroupReactive(s.trSig("Per-project overrides"), func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(12, 16, 14, 16), style.Gap(8)).Children(func() {
			ui.Text(s.trSig("A project can use another backend, opt out (None), or mount itself read-only for every agent. DAG node sandbox_cfg still wins for its node.")).
				Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().TextMuted }))
			ui.For(keys, func(key string) string { return key }, func(key string) {
				s.sandboxProjectRow(key, func() domain.SandboxProjectOverride { return draft().Projects[key] }, backends, tr)
			})
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
				ui.Box().Style(style.Grow(1), style.MinWidth(100)).Children(func() {
					s.cliStyledTextField("sandbox-proj-new", path, s.trSig("Project folder"), func(value string) { state.newProjPath = value })
				})
				ui.Show(func() bool { return current.Get() != "" && path.Get() == "" }, func() {
					lobeBtn(s.pal, "sandbox-proj-current", s.trSig("Current project"), btnOpts{Size: ltheme.Small, Icon: kubai.Folder()}).
						OnClick(func() {
							state.newProjPath = current.Peek()
							path.Set(state.newProjPath)
						})
				})
				lobeBtn(s.pal, "sandbox-proj-add", s.trSig("Add"), btnOpts{
					Size: ltheme.Small, Icon: kubai.Plus(), DisabledFn: func() bool { return strings.TrimSpace(path.Get()) == "" },
				}).OnClick(func() {
					if value := strings.TrimSpace(path.Peek()); value != "" {
						state.newProjPath = ""
						path.Set("")
						s.updateSandboxProject(filepath.Clean(value), func(o *domain.SandboxProjectOverride) {
							*o = domain.SandboxProjectOverride{Backend: domain.SandboxNone}
						})
					}
				})
			})
		})
	})
}

func (s *desktop) sandboxProjectRow(path string, override func() domain.SandboxProjectOverride, backends func() []domain.SandboxBackendOption, tr style.Attr) {
	key := "sandbox-proj-" + domain.Digest([]byte(path))[:10]
	ui.Row().Key(key).Style(style.Width(style.Fill), style.MinHeight(34), style.Padding(4, 6, 4, 12),
		style.Gap(8), style.Radius(radiusControl), style.Align(style.Center), style.Wrap(true), style.BorderWidth(1), tr,
		s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(settingsGlassTint(p, 0.30, 0.24)), style.BorderColor(p.BorderSubtle))
		}),
	).Children(func() {
		s.sandboxPathText(path)
		ui.Dynamic(func() {
			_ = s.rxInit().language.Get()
			choices := []string{domain.SandboxInherit, domain.SandboxNone}
			labels := []string{s.tr("Inherit"), s.tr("No sandbox")}
			for _, o := range backends() {
				if o.ID != domain.SandboxNone && o.Selectable() {
					choices = append(choices, o.ID)
					labels = append(labels, domain.SandboxBackendLabel(o.ID))
				}
			}
			settingsGlassSegmented(s.pal, key+"-b", labels, func() int { return slices.Index(choices, override().Backend) }, func(i int) {
				s.updateSandboxProject(path, func(o *domain.SandboxProjectOverride) { o.Backend = choices[i] })
			})
		})
		nebulaToggleSwitch(s.pal, key+"-ro", s.trSig("Project read-only"), func() bool { return override().ProjectRead }, false, func(next bool) {
			s.updateSandboxProject(path, func(o *domain.SandboxProjectOverride) { o.ProjectRead = next })
		})
		sidebarIconBtn(s.pal, key+"-rm", s.trSig("Remove"), "", kubai.Trash2(), false, false).OnClick(func() {
			d := s.sandboxUI.draft
			d.Projects = maps.Clone(d.Projects)
			delete(d.Projects, path)
			s.saveSandboxConfig(d)
		})
	})
}

func (s *desktop) sandboxPathText(path string) {
	ui.Text(path).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5),
		style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true), style.Ellipsis("…"),
		style.Grow(1), style.MinWidth(0))
}

func (s *desktop) updateSandboxProject(path string, fn func(*domain.SandboxProjectOverride)) {
	d := s.sandboxUI.draft
	d.Projects = maps.Clone(d.Projects)
	if d.Projects == nil {
		d.Projects = make(map[string]domain.SandboxProjectOverride)
	}
	ov := d.Projects[path]
	fn(&ov)
	d.Projects[path] = ov
	s.saveSandboxConfig(d)
}

func (s *desktop) sandboxTestResultPanel(res domain.SandboxTestResult, tr style.Attr) {
	colors := func(p palette) (accent, surface style.Color) {
		if res.OK {
			return p.Success, p.SuccessSurface
		}
		return p.Danger, p.DangerSurface
	}
	icon, title := kubai.ShieldCheck(), s.trSig("Sandbox works")
	if !res.OK {
		icon, title = kubai.ShieldAlert(), s.trSig("Sandbox test failed")
	}
	ui.Column().Key("sandbox-test-result").Style(style.Width(style.Fill), style.Padding(12, 14),
		style.Gap(8), style.Radius(radiusCard), style.BorderWidth(1), tr, s.palStyle(func(p palette) style.Attr {
			accent, surface := colors(p)
			return style.Of(style.Background(surface), style.BorderColor(accent.Alpha(0.32)))
		}),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Icon(icon).Style(style.FontSize(15), style.NoShrink(true), style.TextColor(func() style.Color { accent, _ := colors(s.pal()); return accent }))
			ui.Text(title).Style(style.FontSize(13), style.FontWeight(620), style.Grow(1), style.MinWidth(0),
				style.TextColor(func() style.Color { return s.pal().Text }))
			if res.DurationMs > 0 {
				ui.Text(fmt.Sprintf("%d ms", res.DurationMs)).Style(style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
			}
		})
		for _, check := range res.Checks {
			ui.Text("• "+check).Style(style.Font(func() string { return s.pal().CodeFont }),
				style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().Text }))
		}
		if res.Error != "" {
			ui.Text(res.Error).Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().Danger })).Selectable()
		}
		if out := strings.TrimSpace(res.Output); out != "" && len(res.Checks) == 0 {
			ui.Text(out).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11),
				style.TextColor(func() style.Color { return s.pal().TextMuted })).Selectable()
		}
	})
}

// sandboxChip shows the active backend or a degraded isolation warning.
func (s *desktop) sandboxChip(key, label string, warn bool, tooltip string) {
	if strings.TrimSpace(label) == "" {
		return
	}
	icon := kubai.ShieldCheck()
	if warn {
		icon = kubai.ShieldAlert()
	}
	colors := func(p palette) (style.Color, style.Color) {
		if warn {
			return p.Warning, p.WarningSurface
		}
		return p.Success, p.SuccessSurface
	}
	fg := func() style.Color { color, _ := colors(s.pal()); return color }
	chip := ui.Row().Key(key).Style(style.Height(22), style.Padding(0, 7), style.Gap(4), style.Radius(6),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
			col, bg := colors(p)
			reduced := s.reduceMotion() || s.themeWaveActive()
			attrs := style.Of(style.Background(bg), style.BorderColor(col.Alpha(0.32)), uiMotionTransition(p, reduced))
			if reduced || p.InstantTransition {
				return attrs
			}
			return style.Of(attrs, style.Enter(style.Opacity(0), style.Y(-4)), style.Exit(style.Opacity(0), style.Y(-4)))
		}),
	)
	chip.Children(func() {
		ui.Icon(icon).Style(style.FontSize(10.5), style.TextColor(fg), style.NoShrink(true))
		ui.Text(label).Style(style.FontSize(11), style.FontWeight(560), style.TextColor(fg), style.SingleLine(true),
			style.Ellipsis("…"), style.MaxWidth(130))
	})
	if tooltip != "" {
		overlay.Tooltip(chip, tooltip, overlay.TooltipProps{})
	}
}
