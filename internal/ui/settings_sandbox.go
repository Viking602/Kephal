package ui

import (
	"fmt"
	"path/filepath"
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/sandbox"
	"kephal/internal/ui/kubai"
)

// settingsTabSandbox is the Settings tab index of the Sandbox / 隔离 page.
const settingsTabSandbox = 12

type sandboxSettingsUIState struct {
	caps    domain.SandboxCapabilities
	draft   domain.SandboxConfig
	loaded  bool
	loading bool
	saving  bool
	saveSeq int

	testing bool
	test    *domain.SandboxTestResult

	newBindPath   string
	newBindAccess string
	newProjPath   string
}

// sandboxNavBadge shows the active backend next to the nav entry (empty for None).
func (s *desktop) sandboxNavBadge() string {
	b := domain.NormalizeSandboxBackend(s.runtimeSettings.Sandbox.Backend)
	if b == domain.SandboxNone {
		return ""
	}
	return domain.SandboxBackendLabel(b)
}

// activeSandboxBadge returns the short label of the effective backend for dir
// ("" when agents run on the host) for session / terminal / DAG headers.
func (s *desktop) activeSandboxBadge(dir string) string {
	b := s.runtimeSettings.Sandbox.EffectiveBackend(strings.TrimSpace(dir))
	if b == domain.SandboxNone {
		return ""
	}
	return domain.SandboxBackendLabel(b)
}

func (s *desktop) ensureSandboxCapsDefaults() {
	if len(s.sandboxUI.caps.Backends) > 0 {
		return
	}
	cfg := domain.NormalizeSandboxConfig(s.runtimeSettings.Sandbox)
	s.sandboxUI.draft = cfg
	if s.connected && s.writes != nil {
		// Never probe on the UI thread while the daemon can do it asynchronously.
		s.sandboxUI.caps = domain.SandboxCapabilities{Config: cfg, Backends: sandbox.StaticOptions()}
		return
	}
	s.sandboxUI.caps = domain.SandboxCapabilities{Config: cfg, Backends: sandbox.Detect(cfg)}
	s.sandboxUI.loaded = true
}

func (s *desktop) applySandboxCaps(out domain.SandboxCapabilities) {
	out.Config = domain.NormalizeSandboxConfig(out.Config)
	s.sandboxUI.caps = out
	s.sandboxUI.draft = out.Config
	s.runtimeSettings.Sandbox = out.Config.Clone()
	s.settingsDraft.Sandbox = out.Config.Clone()
}

func (s *desktop) loadSandboxConfig(force bool) {
	s.ensureSandboxCapsDefaults()
	if s.writes == nil || !s.connected {
		if force {
			s.sandboxUI.caps.Backends = sandbox.Detect(s.sandboxUI.draft)
		}
		s.sandboxUI.loaded = true
		return
	}
	if s.sandboxUI.loading || (s.sandboxUI.loaded && !force) {
		return
	}
	s.sandboxUI.loading = true
	var out domain.SandboxCapabilities
	s.callQuiet("sandbox.config.get", app.SandboxConfigGetParams{}, &out, func(err error) {
		s.sandboxUI.loading = false
		s.sandboxUI.loaded = true
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.applySandboxCaps(out)
		if force {
			s.pushSaveToast(s.tr("Rescanned sandbox backends"))
		}
	})
}

func (s *desktop) saveSandboxConfig(next domain.SandboxConfig) {
	clean := domain.NormalizeSandboxConfig(next)
	s.sandboxUI.saveSeq++
	seq := s.sandboxUI.saveSeq
	// Optimistic: every settings copy switches immediately (no snap-back).
	s.sandboxUI.draft = clean
	s.sandboxUI.caps.Config = clean
	s.runtimeSettings.Sandbox = clean.Clone()
	s.settingsDraft.Sandbox = clean.Clone()
	s.sandboxUI.test = nil
	toast := s.tr("Saved sandbox settings")
	if s.writes == nil || !s.connected {
		s.sandboxUI.caps.PolicyPreview = ""
		s.pushSaveToast(toast)
		return
	}
	s.sandboxUI.saving = true
	var out domain.SandboxCapabilities
	s.callQuiet("sandbox.config.save", clean, &out, func(err error) {
		if seq != s.sandboxUI.saveSeq {
			return
		}
		s.sandboxUI.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.loadSandboxConfig(true)
			return
		}
		s.applySandboxCaps(out)
		s.pushSaveToast(toast)
	})
}

func (s *desktop) runSandboxTest() {
	if s.sandboxUI.testing {
		return
	}
	if s.writes == nil || !s.connected {
		s.sandboxUI.test = &domain.SandboxTestResult{Backend: s.sandboxUI.draft.Backend, Error: s.tr("Connect to the Kephal daemon to run the sandbox test.")}
		return
	}
	s.sandboxUI.testing = true
	s.sandboxUI.test = nil
	var out domain.SandboxTestResult
	s.callQuiet("sandbox.test", s.sandboxUI.draft, &out, func(err error) {
		s.sandboxUI.testing = false
		if err != nil {
			out = domain.SandboxTestResult{Backend: s.sandboxUI.draft.Backend, Error: err.Error()}
		}
		s.sandboxUI.test = &out
	})
}

// Tab 12: Sandbox / 隔离 — OS-level process isolation for every agent launch.
func (s *desktop) settingsSandboxPage(c *ui.Context, p palette, narrow bool) {
	s.ensureSandboxCapsDefaults()
	if !s.sandboxUI.loaded && !s.sandboxUI.loading && s.connected {
		s.loadSandboxConfig(false)
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	tr := pr3ElementTransition(p, reduceMotion)
	draft := domain.NormalizeSandboxConfig(s.sandboxUI.draft)

	s.settingsPageHeader(c, p, s.tr("Sandbox"),
		s.tr("Run agents, CLI tabs and DAG nodes inside an OS-level sandbox. The project stays writable; the rest of your home is hidden."),
		func() {
			settingsGlassButton(c, p, "sandbox-refresh-btn", s.tr("Rescan"), kubai.RefreshCw(), false, s.sandboxUI.loading, false, func() {
				s.loadSandboxConfig(true)
			})
		})

	// ── Group 1: backend picker (same card grid as the terminal-host picker) ──
	const cardH float32 = 108
	s.settingsFlatGroup(c, p, s.tr("Isolation backend"), func() {
		ui.Column(c).FillWidth().Padding(14, 16, 14, 16).Gap(10).Children(func() {
			opts := s.sandboxUI.caps.Backends
			cols := 2
			if narrow {
				cols = 1
			}
			for i := 0; i < len(opts); i += cols {
				row := opts[i:min(i+cols, len(opts))]
				ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
					for _, o := range row {
						s.sandboxBackendCard(c, p, o, draft.Backend == o.ID, cardH, tr)
					}
					for k := len(row); k < cols; k++ {
						ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(cardH).Border(1.5, ui.Transparent)
					}
				})
			}
			containerSel := domain.SandboxIsContainer(draft.Backend)
			s.cliAnimatedDisclosure(c, p, "sandbox-image-fold", containerSel, reduceMotion, func() {
				ui.Column(c).FillWidth().Padding(12, 14).Gap(8).Radius(radiusCard).
					Background(settingsGlassTint(p, 0.36, 0.30)).Border(1, p.BorderSubtle).Children(func() {
					ui.Text(c, s.tr("Container image (DAG nodes may override it with sandbox_cfg.image)")).FontSize(12).FontWeight(600).TextColor(p.Text)
					s.cliStyledTextField(c, p, "sandbox-image-in", &s.sandboxUI.draft.ContainerImage, domain.DefaultSandboxImage)
					ui.Text(c, s.tr("The agent CLI must be runnable inside the image; /nix is mounted read-only when present.")).FontSize(11.5).TextColor(p.TextMuted)
					ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
						lobeBtn(c, p, "sandbox-image-save", s.tr("Save & Apply"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Check(), Loading: s.sandboxUI.saving}).
							OnClick(func() { s.saveSandboxConfig(s.sandboxUI.draft) })
					})
				})
			})
		})
	})

	// ── Group 2: policy switches ──
	s.settingsFlatGroup(c, p, s.tr("Policy"), func() {
		s.settingsFlatRow(c, p, s.tr("Network access"), s.tr("Off isolates the network namespace: agents then cannot reach model APIs, so use it for DAG shell nodes and offline tools."), true, func() {
			nebulaToggleSwitch(c, p, "sandbox-net-switch", s.tr("Network access"), draft.NetworkEnabled(), false, func(next bool) {
				d := s.sandboxUI.draft
				d.Network = &next
				s.saveSandboxConfig(d)
			})
		})
		s.settingsFlatRow(c, p, s.tr("Expose SSH agent"), s.tr("Bind $SSH_AUTH_SOCK so git over SSH works inside the sandbox."), true, func() {
			nebulaToggleSwitch(c, p, "sandbox-ssh-switch", s.tr("Expose SSH agent"), draft.SSHAgent, false, func(next bool) {
				d := s.sandboxUI.draft
				d.SSHAgent = next
				s.saveSandboxConfig(d)
			})
		})
		s.settingsFlatRow(c, p, s.tr("GPU passthrough"), s.tr("Pass /dev/dri and NVIDIA devices to every launch (DAG nodes with gpu: true always get them)."), false, func() {
			nebulaToggleSwitch(c, p, "sandbox-gpu-switch", s.tr("GPU passthrough"), draft.GPU, false, func(next bool) {
				d := s.sandboxUI.draft
				d.GPU = next
				s.saveSandboxConfig(d)
			})
		})
	})

	// ── Group 3: extra binds ──
	s.settingsFlatGroup(c, p, s.tr("Extra paths"), func() {
		ui.Column(c).FillWidth().Padding(12, 16, 14, 16).Gap(8).Children(func() {
			ui.Text(c, s.tr("Expose more host paths (tool caches, SDKs) read-only or read-write, or hide paths with deny.")).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			for i, b := range draft.ExtraBinds {
				idx, bind := i, b
				s.sandboxPathRow(c, p, fmt.Sprintf("sandbox-bind-%d", idx), bind.Path, bind.Access, tr, func(acc string) {
					d := s.sandboxUI.draft
					d.ExtraBinds = slices.Clone(d.ExtraBinds)
					d.ExtraBinds[idx].Access = acc
					s.saveSandboxConfig(d)
				}, func() {
					d := s.sandboxUI.draft
					d.ExtraBinds = slices.Delete(slices.Clone(d.ExtraBinds), idx, idx+1)
					s.saveSandboxConfig(d)
				})
			}
			if s.sandboxUI.newBindAccess == "" {
				s.sandboxUI.newBindAccess = domain.SandboxAccessRO
			}
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Box(c).Grow(1).MinWidth(0).Children(func() {
					s.cliStyledTextField(c, p, "sandbox-bind-new", &s.sandboxUI.newBindPath, s.tr("Absolute path or ~/path"))
				})
				s.sandboxAccessPills(c, p, "sandbox-bind-new-acc", s.sandboxUI.newBindAccess, tr, func(a string) { s.sandboxUI.newBindAccess = a })
				lobeBtn(c, p, "sandbox-bind-add", s.tr("Add"), btnOpts{Size: ltheme.Small, Icon: kubai.Plus(), Disabled: strings.TrimSpace(s.sandboxUI.newBindPath) == ""}).
					OnClick(func() {
						path := strings.TrimSpace(s.sandboxUI.newBindPath)
						if path == "" {
							return
						}
						d := s.sandboxUI.draft
						d.ExtraBinds = append(slices.Clone(d.ExtraBinds), domain.SandboxBind{Path: path, Access: s.sandboxUI.newBindAccess})
						s.sandboxUI.newBindPath = ""
						s.saveSandboxConfig(d)
					})
			})
		})
	})

	// ── Group 4: per-project overrides ──
	s.settingsFlatGroup(c, p, s.tr("Per-project overrides"), func() {
		ui.Column(c).FillWidth().Padding(12, 16, 14, 16).Gap(8).Children(func() {
			ui.Text(c, s.tr("A project can use another backend, opt out (None), or mount itself read-only for every agent. DAG node sandbox_cfg still wins for its node.")).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			keys := make([]string, 0, len(draft.Projects))
			for k := range draft.Projects {
				keys = append(keys, k)
			}
			slices.Sort(keys)
			for _, k := range keys {
				path, ov := k, draft.Projects[k]
				s.sandboxProjectRow(c, p, path, ov, tr)
			}
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Box(c).Grow(1).MinWidth(0).Children(func() {
					s.cliStyledTextField(c, p, "sandbox-proj-new", &s.sandboxUI.newProjPath, s.tr("Project folder"))
				})
				if cur := strings.TrimSpace(s.currentProjectPathForSandbox()); cur != "" && s.sandboxUI.newProjPath == "" {
					lobeBtn(c, p, "sandbox-proj-current", s.tr("Current project"), btnOpts{Size: ltheme.Small, Icon: kubai.Folder()}).
						OnClick(func() { s.sandboxUI.newProjPath = cur })
				}
				lobeBtn(c, p, "sandbox-proj-add", s.tr("Add"), btnOpts{Size: ltheme.Small, Icon: kubai.Plus(), Disabled: strings.TrimSpace(s.sandboxUI.newProjPath) == ""}).
					OnClick(func() {
						path := strings.TrimSpace(s.sandboxUI.newProjPath)
						if path == "" {
							return
						}
						d := s.sandboxUI.draft
						projects := map[string]domain.SandboxProjectOverride{}
						for k, v := range d.Projects {
							projects[k] = v
						}
						projects[filepath.Clean(path)] = domain.SandboxProjectOverride{Backend: domain.SandboxNone}
						d.Projects = projects
						s.sandboxUI.newProjPath = ""
						s.saveSandboxConfig(d)
					})
			})
		})
	})

	// ── Group 5: effective policy preview + test ──
	s.settingsFlatGroup(c, p, s.tr("Effective policy"), func() {
		ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
			preview := strings.TrimSpace(s.sandboxUI.caps.PolicyPreview)
			if preview == "" {
				preview = s.tr("Policy preview appears after the daemon applies the settings.")
			}
			ui.Box(c.Key("sandbox-preview-box")).FillWidth().Padding(10, 12).Radius(radiusControl).
				Background(settingsGlassTint(p, 0.34, 0.28)).Border(1, p.BorderSubtle).Transition(tr).Children(func() {
				ui.Text(c.Key("sandbox-policy-preview"), preview).Font(p.CodeFont).FontSize(11.5).LineHeight(1.5).TextColor(p.Text).Selectable()
			})
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				settingsGlassButton(c, p, "sandbox-reset-btn", s.tr("Reset to None (host)"), kubai.RotateCcw(), false, false, false, func() {
					d := s.sandboxUI.draft
					d.Backend = domain.SandboxNone
					s.saveSandboxConfig(d)
				})
				ui.Spacer(c)
				lobeBtn(c, p, "sandbox-test-btn", s.tr("Test sandbox"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.FlaskConical(), Loading: s.sandboxUI.testing}).
					OnClick(func() { s.runSandboxTest() })
			})
			res := s.sandboxUI.test
			s.cliAnimatedDisclosure(c, p, "sandbox-test-fold", res != nil, reduceMotion, func() {
				if res == nil {
					return
				}
				s.sandboxTestResultPanel(c, p, *res, tr)
			})
		})
	})
}

func (s *desktop) currentProjectPathForSandbox() string {
	return s.projectFor(s.activeBoardProjectID()).Path
}

func (s *desktop) sandboxBackendCard(c *ui.Context, p palette, o domain.SandboxBackendOption, selected bool, cardH float32, tr ui.ElementTransition) {
	zh := s.isZH()
	selectable := o.Selectable()
	dimmed := !selectable && !selected
	name, desc, reason := o.Name, o.Desc, o.Reason
	if zh {
		name = firstNonEmpty(o.NameZH, o.Name)
		desc = firstNonEmpty(o.DescZH, o.Desc)
		reason = firstNonEmpty(o.ReasonZH, o.Reason)
	}
	card := ui.ButtonBase(c.Key("sandbox-opt-"+o.ID)).Label(name).
		Grow(1).Basis(0).MinWidth(0).Height(cardH).Clip().
		Padding(11, 13).Gap(5).Radius(radiusCard).
		Column().AlignItems(ui.Start).Justify(ui.Start).
		Disabled(dimmed).Transition(tr)
	if dimmed {
		card.Cursor(ui.CursorNotAllowed).Opacity(0.56)
	} else {
		card.Cursor(ui.CursorPointer)
	}
	switch {
	case selected:
		card.Background(settingsGlassActivePillBg(p)).Border(1.5, p.Accent)
	case !dimmed && card.Hovered():
		card.Background(settingsGlassHoverBg(p)).Border(1.5, p.BorderStrong)
	default:
		card.Background(settingsGlassTint(p, 0.34, 0.28)).Border(1.5, p.BorderSubtle)
	}
	titleCol, descCol := p.Text, p.TextMuted
	if dimmed {
		titleCol, descCol = p.TextMuted, p.TextSubtle
	}
	card.Children(func() {
		ui.Row(c).FillWidth().Height(20).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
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
			icCol := p.IconMuted
			if selected {
				icCol = p.Accent
			} else if dimmed {
				icCol = p.TextSubtle
			}
			ui.Icon(c, icon).FontSize(14).TextColor(icCol).Shrink(0)
			ui.Text(c, name).FontSize(13).FontWeight(620).TextColor(titleCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			badge, bCol, bBg := s.tr("Detected"), p.Success, p.SuccessSurface
			switch {
			case o.ID == domain.SandboxNone:
				badge, bCol, bBg = s.tr("Default"), p.Accent, p.AccentSurface
			case o.Available && !o.Implemented:
				badge, bCol, bBg = s.tr("Not supported yet"), p.TextMuted, p.Surface
			case !o.Available && o.Path != "":
				badge, bCol, bBg = s.tr("Unavailable"), p.TextSubtle, p.Surface
			case !o.Available:
				badge, bCol, bBg = s.tr("Not found"), p.TextSubtle, p.Surface
			}
			ui.Box(c.Key("sandbox-badge-"+o.ID)).Height(19).Padding(0, 7).Radius(999).Center().Shrink(0).
				Background(bBg).Border(1, bCol.Alpha(0.28)).Transition(tr).Children(func() {
				ui.Text(c, badge).FontSize(10).FontWeight(580).TextColor(bCol).SingleLine()
			})
		})
		if desc != "" {
			ui.Text(c, desc).FontSize(11.5).LineHeight(1.38).TextColor(descCol).Grow(1).MinHeight(0)
		}
		meta := o.Path
		if o.Version != "" {
			meta = strings.TrimSpace(o.Version + "  " + o.Path)
		}
		if !o.Available && reason != "" {
			meta = reason
		}
		if meta != "" {
			ui.Text(c, meta).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").FillWidth().Shrink(0)
		}
	}).OnClick(func() {
		if !selectable || s.sandboxUI.draft.Backend == o.ID {
			return
		}
		d := s.sandboxUI.draft
		d.Backend = o.ID
		s.saveSandboxConfig(d)
	})
}

func (s *desktop) sandboxAccessPills(c *ui.Context, p palette, key, current string, tr ui.ElementTransition, onPick func(string)) {
	ui.Row(c.Key(key)).Gap(4).Shrink(0).AlignItems(ui.Center).Children(func() {
		for _, acc := range []string{domain.SandboxAccessRO, domain.SandboxAccessRW, domain.SandboxAccessDeny} {
			a := acc
			label := map[string]string{"ro": s.tr("Read-only"), "rw": s.tr("Read-write"), "deny": s.tr("Hidden")}[a]
			pill := ui.ButtonBase(c.Key(key+"-"+a)).Label(label).Height(26).Padding(0, 9).Radius(radiusControl).
				AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(tr)
			sel := current == a
			switch {
			case sel:
				pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent)
			case pill.Hovered():
				pill.Background(settingsGlassHoverBg(p)).Border(1, p.BorderStrong)
			default:
				pill.Background(settingsGlassTint(p, 0.30, 0.24)).Border(1, p.BorderSubtle)
			}
			col := p.TextMuted
			if sel {
				col = p.Text
			}
			pill.Children(func() {
				ui.Text(c, label).FontSize(11.5).FontWeight(560).TextColor(col).SingleLine()
			}).OnClick(func() {
				if !sel {
					onPick(a)
				}
			})
		}
	})
}

func (s *desktop) sandboxPathRow(c *ui.Context, p palette, key, path, access string, tr ui.ElementTransition, onAccess func(string), onRemove func()) {
	ui.Row(c.Key(key)).FillWidth().Height(34).Padding(0, 6, 0, 12).Gap(8).Radius(radiusControl).AlignItems(ui.Center).
		Background(settingsGlassTint(p, 0.30, 0.24)).Border(1, p.BorderSubtle).Transition(tr).Children(func() {
		ui.Text(c, path).Font(p.CodeFont).FontSize(11.5).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
		s.sandboxAccessPills(c, p, key+"-acc", access, tr, onAccess)
		sidebarIconBtn(c, p, key+"-rm", s.tr("Remove"), "", kubai.Trash2(), false, false).OnClick(onRemove)
	})
}

func (s *desktop) sandboxProjectRow(c *ui.Context, p palette, path string, ov domain.SandboxProjectOverride, tr ui.ElementTransition) {
	key := "sandbox-proj-" + domain.Digest([]byte(path))[:10]
	ui.Row(c.Key(key)).FillWidth().MinHeight(34).Padding(4, 6, 4, 12).Gap(8).Radius(radiusControl).AlignItems(ui.Center).
		Background(settingsGlassTint(p, 0.30, 0.24)).Border(1, p.BorderSubtle).Transition(tr).Children(func() {
		ui.Text(c, path).Font(p.CodeFont).FontSize(11.5).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
		// Backend chooser: Inherit, None, then selectable backends.
		choices := []string{domain.SandboxInherit, domain.SandboxNone}
		for _, o := range s.sandboxUI.caps.Backends {
			if o.ID != domain.SandboxNone && o.Selectable() {
				choices = append(choices, o.ID)
			}
		}
		ui.Row(c).Gap(4).Shrink(0).Children(func() {
			for _, ch := range choices {
				id := ch
				label := domain.SandboxBackendLabel(id)
				if id == domain.SandboxInherit {
					label = s.tr("Inherit")
				} else if id == domain.SandboxNone {
					label = s.tr("No sandbox")
				}
				sel := ov.Backend == id
				pill := ui.ButtonBase(c.Key(key+"-b-"+firstNonEmpty(id, "inherit"))).Label(label).Height(26).Padding(0, 9).
					Radius(radiusControl).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(tr)
				switch {
				case sel:
					pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent)
				case pill.Hovered():
					pill.Background(settingsGlassHoverBg(p)).Border(1, p.BorderStrong)
				default:
					pill.Background(settingsGlassTint(p, 0.30, 0.24)).Border(1, p.BorderSubtle)
				}
				pill.Children(func() {
					ui.Text(c, label).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine()
				}).OnClick(func() {
					s.updateSandboxProject(path, func(o *domain.SandboxProjectOverride) { o.Backend = id })
				})
			}
		})
		nebulaToggleSwitch(c, p, key+"-ro", s.tr("Project read-only"), ov.ProjectRead, false, func(next bool) {
			s.updateSandboxProject(path, func(o *domain.SandboxProjectOverride) { o.ProjectRead = next })
		})
		sidebarIconBtn(c, p, key+"-rm", s.tr("Remove"), "", kubai.Trash2(), false, false).OnClick(func() {
			d := s.sandboxUI.draft
			projects := map[string]domain.SandboxProjectOverride{}
			for k, v := range d.Projects {
				if k != path {
					projects[k] = v
				}
			}
			d.Projects = projects
			s.saveSandboxConfig(d)
		})
	})
}

func (s *desktop) updateSandboxProject(path string, fn func(*domain.SandboxProjectOverride)) {
	d := s.sandboxUI.draft
	projects := map[string]domain.SandboxProjectOverride{}
	for k, v := range d.Projects {
		projects[k] = v
	}
	ov := projects[path]
	fn(&ov)
	projects[path] = ov
	d.Projects = projects
	s.saveSandboxConfig(d)
}

func (s *desktop) sandboxTestResultPanel(c *ui.Context, p palette, res domain.SandboxTestResult, tr ui.ElementTransition) {
	accent, surface, icon := p.Success, p.SuccessSurface, kubai.ShieldCheck()
	title := s.tr("Sandbox works")
	if !res.OK {
		accent, surface, icon = p.Danger, p.DangerSurface, kubai.ShieldAlert()
		title = s.tr("Sandbox test failed")
	}
	ui.Column(c.Key("sandbox-test-result")).FillWidth().Padding(12, 14).Gap(8).Radius(radiusCard).
		Background(surface).Border(1, accent.Alpha(0.32)).Transition(tr).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, icon).FontSize(15).TextColor(accent).Shrink(0)
			ui.Text(c, title).FontSize(13).FontWeight(620).TextColor(p.Text).Grow(1).MinWidth(0)
			if res.DurationMs > 0 {
				ui.Text(c, fmt.Sprintf("%d ms", res.DurationMs)).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
			}
		})
		for _, ch := range res.Checks {
			ui.Text(c, "• "+ch).Font(p.CodeFont).FontSize(11.5).TextColor(p.Text)
		}
		if res.Error != "" {
			ui.Text(c, res.Error).FontSize(12).LineHeight(1.45).TextColor(p.Danger).Selectable()
		}
		if out := strings.TrimSpace(res.Output); out != "" && len(res.Checks) == 0 {
			ui.Text(c, out).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).Selectable()
		}
	})
}

func firstNonEmpty(v ...string) string {
	for _, s := range v {
		if strings.TrimSpace(s) != "" {
			return s
		}
	}
	return ""
}

// sandboxChip renders a compact shield chip naming the sandbox backend (or a
// warning when isolation is degraded). It fades/slides in and out over the
// product's 200 ms motion curve and mounts nothing once fully hidden.
func (s *desktop) sandboxChip(c *ui.Context, p palette, key, label string, warn bool, tooltip string) {
	show := strings.TrimSpace(label) != ""
	host := ui.Row(c.Key(key + "-host")).Shrink(0).AlignItems(ui.Center)
	target := boolToF32(show)
	var prog float32
	if s.reduceMotion(c) || s.themeWave.active || p.Transition.Duration < 0 {
		prog = host.Jump("sb-chip", target)
	} else {
		prog = clampF32(host.AnimateTo("sb-chip", target, ui.Animation{Duration: pr3MotionDur, Ease: motion.SoftEase}), 0, 1)
	}
	mem := ui.Local(host, "sb-chip-label", func() *string { v := ""; return &v })
	if show {
		**mem = label
	}
	if prog <= 0.001 {
		return
	}
	text := **mem
	col, bg, icon := p.Success, p.SuccessSurface, kubai.ShieldCheck()
	if warn {
		col, bg, icon = p.Warning, p.WarningSurface, kubai.ShieldAlert()
	}
	host.Children(func() {
		chip := ui.Row(c.Key(key)).Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
			Background(bg).Border(1, col.Alpha(0.32)).Transition(pr3ElementTransition(p, s.reduceMotion(c)))
		if prog < 0.999 {
			chip.Opacity(prog).Translate(0, (1-prog)*-4)
		}
		chip.Children(func() {
			ui.Icon(c, icon).FontSize(10.5).TextColor(col).Shrink(0)
			ui.Text(c, text).FontSize(11).FontWeight(560).TextColor(col).SingleLine().Ellipsis("…").MaxWidth(130)
		})
		if tooltip != "" {
			overlay.Tooltip(c, chip, tooltip, overlay.TooltipProps{})
		}
	})
}
