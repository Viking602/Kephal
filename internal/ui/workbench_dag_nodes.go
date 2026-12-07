package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/ui/kubai"
)

type dagNodeStudioState struct {
	search         string
	activePluginID string
	loadedID       string
	editing        app.DAGNodePlugin
	inputsDraft    string
	outputsDraft   string
	cmdDraft       string
	jsonMode       bool
	codeEditor     *editor.State
	editorLang     string
	editorGen      uint64
	msg            string
	msgErr         bool
	saving         bool
	compactTab     int
	emptyAnim      presenceAnim
}

func (s *desktop) loadPluginIntoNodeStudioSilent(np app.DAGNodePlugin) {
	ns := &s.workbench.dag.ns
	raw, _ := json.Marshal(np)
	var cp app.DAGNodePlugin
	_ = json.Unmarshal(raw, &cp)
	if cp.Sandbox.Mode == "" {
		cp.Sandbox.Mode = "worktree"
	}
	if cp.ScriptName == "" {
		switch cp.Runner.Kind {
		case "exec":
			cp.ScriptName = "entrypoint.sh"
		case "jev":
			cp.ScriptName = "question.txt"
		default:
			cp.ScriptName = "prompt.md"
		}
	}
	ns.activePluginID = cp.ID
	ns.loadedID = cp.ID
	ns.editing = cp
	ns.inputsDraft = strings.Join(cp.Inputs, ", ")
	ns.outputsDraft = strings.Join(cp.Outputs, ", ")
	ns.cmdDraft = strings.Join(cp.Runner.Command, " ")
	ns.jsonMode = false
	ns.msg = ""
	ns.msgErr = false
	s.resetNodeStudioCodeEditor(cp.ScriptBody, cp.ScriptName)
}

func (s *desktop) loadPluginIntoNodeStudio(np app.DAGNodePlugin) {
	s.loadPluginIntoNodeStudioSilent(np)
	s.bumpNS()
}

func (s *desktop) resetNodeStudioCodeEditor(content, filename string) {
	ns := &s.workbench.dag.ns
	buf := editor.NewBuffer(content)
	if lang := editor.LanguageFor(filename); lang != nil {
		buf.SetLanguage(lang)
	}
	ns.codeEditor = &editor.State{
		Buffer:   buf,
		Font:     editor.Font{Family: s.codeFontFamily(), Size: 12.5},
		SoftWrap: true,
	}
	ns.editorLang = filename
	ns.editorGen++
}

func (s *desktop) collectNodeStudioFormIntoEditing() error {
	ns := &s.workbench.dag.ns
	if ns.jsonMode {
		if ns.codeEditor != nil && ns.codeEditor.Buffer != nil {
			var parsed app.DAGNodePlugin
			if err := json.Unmarshal([]byte(ns.codeEditor.Buffer.String()), &parsed); err != nil {
				return err
			}
			ns.editing = parsed
			ns.inputsDraft = strings.Join(parsed.Inputs, ", ")
			ns.outputsDraft = strings.Join(parsed.Outputs, ", ")
			ns.cmdDraft = strings.Join(parsed.Runner.Command, " ")
		}
		return nil
	}
	ns.editing.ID = strings.TrimSpace(ns.editing.ID)
	ns.editing.Name = strings.TrimSpace(ns.editing.Name)
	ns.editing.Version = strings.TrimSpace(ns.editing.Version)
	if ns.editing.Version == "" {
		ns.editing.Version = "0.1.0"
	}
	ns.editing.Description = strings.TrimSpace(ns.editing.Description)
	ns.editing.Inputs = splitCommaTrimmed(ns.inputsDraft)
	ns.editing.Outputs = splitCommaTrimmed(ns.outputsDraft)
	if len(ns.editing.Outputs) == 0 {
		ns.editing.Outputs = []string{"next"}
	}
	ns.editing.Runner.Command = strings.Fields(ns.cmdDraft)
	ns.editing.ScriptName = strings.TrimSpace(ns.editing.ScriptName)
	if ns.editing.ScriptName == "" {
		ns.editing.ScriptName = "entrypoint.sh"
	}
	if ns.codeEditor != nil && ns.codeEditor.Buffer != nil {
		ns.editing.ScriptBody = ns.codeEditor.Buffer.String()
	}
	return nil
}

func splitCommaTrimmed(raw string) []string {
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if t := strings.TrimSpace(p); t != "" {
			out = append(out, t)
		}
	}
	return out
}

func (s *desktop) createNewNodePluginKind(kind string) {
	d := &s.workbench.dag
	ts := time.Now().UnixNano()
	var blank app.DAGNodePlugin
	zh := s.isZH()
	switch kind {
	case "agent":
		name, desc := "New Agent Node", "Custom AI Agent node plugin"
		if zh {
			name, desc = "新建 AI Agent 节点", "自定义 AI Agent 协作节点插件"
		}
		blank = app.DAGNodePlugin{
			ID:          fmt.Sprintf("agent-node-%d", ts),
			Name:        name,
			Version:     "0.1.0",
			Category:    "agent",
			Description: desc,
			Inputs:      []string{"main"},
			Outputs:     []string{"done", "failed"},
			Sandbox:     app.DAGNodeSandbox{Mode: "worktree", Mounts: []app.DAGNodeMount{{Path: ".", Access: "rw"}}},
			Runner:      app.DAGNodeRunner{Kind: "agent", Runtime: "claude"},
			ScriptName:  "prompt.md",
			ScriptBody:  "在此编写该 Agent 节点的执行指令与验收标准。\n",
		}
	case "human":
		name, desc := "New Human Gate", "Suspend workflow until human approval"
		if zh {
			name, desc = "新建人工审批门禁", "汇总上游结果并挂起等待人工确认放行"
		}
		blank = app.DAGNodePlugin{
			ID:          fmt.Sprintf("human-gate-%d", ts),
			Name:        name,
			Version:     "0.1.0",
			Category:    "gate",
			Description: desc,
			Inputs:      []string{"main"},
			Outputs:     []string{"approved", "rejected"},
			Sandbox:     app.DAGNodeSandbox{Mode: "readonly", Mounts: []app.DAGNodeMount{{Path: ".", Access: "ro"}}},
			Runner:      app.DAGNodeRunner{Kind: "human", Runtime: "human"},
			ScriptName:  "prompt.md",
			ScriptBody:  "请核对上游产物与审查结果，确认是否放行。\n",
		}
	default:
		name, desc := "New Custom Node", "Custom deterministic script or Agent node plugin"
		if zh {
			name, desc = "新建自定义节点", "人类自定义脚本或 Agent 节点插件"
		}
		blank = app.DAGNodePlugin{
			ID:          fmt.Sprintf("custom-node-%d", ts),
			Name:        name,
			Version:     "0.1.0",
			Category:    "exec",
			Description: desc,
			Inputs:      []string{"main"},
			Outputs:     []string{"passed", "failed"},
			Properties:  []app.DAGNodeProperty{{Name: "timeout_sec", Type: "number", Label: "超时秒数", Default: "60"}},
			Sandbox:     app.DAGNodeSandbox{Mode: "host", Mounts: []app.DAGNodeMount{{Path: ".", Access: "rw"}}},
			Runner:      app.DAGNodeRunner{Kind: "exec", Runtime: "shell", Command: []string{"sh", "entrypoint.sh"}},
			ScriptName:  "entrypoint.sh",
			ScriptBody:  "#!/usr/bin/env sh\nset -eu\necho \"Running custom node plugin...\"\n",
		}
	}
	d.plugins = append(d.plugins, blank)
	s.loadPluginIntoNodeStudio(blank)
	s.bumpDAG()
}

func (s *desktop) createNewNodePlugin() {
	s.createNewNodePluginKind("exec")
}

func (s *desktop) saveCurrentNodePlugin() {
	d := &s.workbench.dag
	ns := &d.ns
	if err := s.collectNodeStudioFormIntoEditing(); err != nil {
		ns.msg = "JSON: " + err.Error()
		ns.msgErr = true
		s.bumpNS()
		return
	}
	if ns.editing.ID == "" {
		if s.isZH() {
			ns.msg = "节点插件 ID 不能为空"
		} else {
			ns.msg = "Plugin ID is required"
		}
		ns.msgErr = true
		s.bumpNS()
		return
	}
	// Update local plugin list immediately.
	updated := false
	for i := range d.plugins {
		if d.plugins[i].ID == ns.editing.ID {
			d.plugins[i] = ns.editing
			updated = true
			break
		}
	}
	if !updated {
		d.plugins = append(d.plugins, ns.editing)
	}
	if s.writes == nil || !s.connected {
		ns.msg = fmt.Sprintf("✓ nodes/%s/node.json", ns.editing.ID)
		ns.msgErr = false
		s.pushSaveToast(ns.msg)
		s.bumpNS()
		s.bumpDAG()
		return
	}
	ns.saving = true
	s.bumpNS()
	savedID, editorGen := ns.editing.ID, ns.editorGen
	var out app.DAGPluginSaveResult
	s.writeDAGCatalog("dag.plugin.save", ns.editing, &out, true, func(err error) {
		ns.saving = false
		if err != nil {
			ns.msg = err.Error()
			ns.msgErr = true
			s.bumpNS()
			return
		}
		if out.Node.ID != "" {
			if i := slices.IndexFunc(d.plugins, func(plugin app.DAGNodePlugin) bool { return plugin.ID == savedID }); i >= 0 {
				d.plugins[i] = out.Node
				if ns.editorGen == editorGen {
					s.loadPluginIntoNodeStudioSilent(out.Node)
					ns.msg = fmt.Sprintf("✓ nodes/%s/node.json", out.Node.ID)
					ns.msgErr = false
				}
				s.pushSaveToast("已保存节点插件 · " + out.Node.Name)
			}
		}
		s.bumpNS()
		s.bumpDAG()
	})
}

func (s *desktop) clearNodeStudioEditor() {
	ns := &s.workbench.dag.ns
	ns.activePluginID = ""
	ns.loadedID = ""
	ns.editing = app.DAGNodePlugin{}
	ns.inputsDraft = ""
	ns.outputsDraft = ""
	ns.cmdDraft = ""
	ns.codeEditor = nil
	ns.editorLang = ""
	ns.editorGen++
	ns.jsonMode = false
	ns.msg = ""
	ns.msgErr = false
}

func (s *desktop) deleteNodePluginByID(delID string) {
	d := &s.workbench.dag
	ns := &d.ns
	delID = strings.TrimSpace(delID)
	if delID == "" {
		return
	}
	var removed app.DAGNodePlugin
	kept := make([]app.DAGNodePlugin, 0, len(d.plugins))
	for _, plugin := range d.plugins {
		if plugin.ID == delID {
			removed = plugin
		} else {
			kept = append(kept, plugin)
		}
	}
	d.plugins = kept
	s.syncNodeStudioSelection()
	s.bumpNS()
	deleted := func() { s.pushSaveToast(s.trPair("Node plugin deleted", "已删除节点插件")) }
	if s.writes == nil || !s.connected {
		deleted()
		return
	}
	var out app.DAGPluginSaveResult
	s.writeDAGCatalog("dag.plugin.delete", app.DAGDeleteParams{ID: delID}, &out, true, func(err error) {
		if err != nil {
			if removed.ID != "" && !slices.ContainsFunc(d.plugins, func(plugin app.DAGNodePlugin) bool { return plugin.ID == delID }) {
				d.plugins = append(d.plugins, removed)
			}
		} else {
			deleted()
		}
		if ns.loadedID == "" || !slices.ContainsFunc(d.plugins, func(plugin app.DAGNodePlugin) bool { return plugin.ID == ns.loadedID }) {
			s.syncNodeStudioSelection()
		}
		s.bumpNS()
	})
}

// The saved catalog can change while the editor is open, including to an empty list.
func (s *desktop) syncNodeStudioSelection() {
	d := &s.workbench.dag
	ns := &d.ns
	if len(d.plugins) == 0 {
		if ns.loadedID != "" || ns.editing.ID != "" {
			s.clearNodeStudioEditor()
		}
		return
	}
	target := ns.activePluginID
	if target == "" {
		target = d.plugins[0].ID
	}
	if i := slices.IndexFunc(d.plugins, func(plugin app.DAGNodePlugin) bool { return plugin.ID == target }); i >= 0 {
		if ns.loadedID != target {
			s.loadPluginIntoNodeStudioSilent(d.plugins[i])
		}
		return
	}
	s.loadPluginIntoNodeStudioSilent(d.plugins[0])
}

func (s *desktop) deleteCurrentNodePlugin() {
	delID := strings.TrimSpace(s.workbench.dag.ns.editing.ID)
	if delID == "" {
		delID = strings.TrimSpace(s.workbench.dag.ns.loadedID)
	}
	s.deleteNodePluginByID(delID)
}

func (s *desktop) testCurrentNodePlugin() {
	ns := &s.workbench.dag.ns
	if err := s.collectNodeStudioFormIntoEditing(); err != nil {
		ns.msg = "JSON: " + err.Error()
		ns.msgErr = true
		s.bumpNS()
		return
	}
	kind := ns.editing.Runner.Kind
	runner := ns.editing.Runner.Runtime
	if kind == "exec" {
		kind = "shell"
		runner = "shell"
	}
	s.launchSingleDAGNode(app.DAGNode{
		Title:   ns.editing.Name,
		Kind:    kind,
		Runner:  runner,
		Sandbox: formatDAGSandboxMounts(ns.editing.Sandbox),
		Desc:    ns.editing.Description,
		Prompt:  ns.editing.ScriptBody,
	})
}

func (s *desktop) renderNativeDAGNodeStudio() {
	c := ui.Current()
	d := &s.workbench.dag
	ns := &d.ns
	wrx := s.wbRx()
	ui.Watch(func() [2]uint64 { return [2]uint64{wrx.dagRev.Get(), wrx.nsRev.Get()} }, func(_, _ [2]uint64) {
		before := ns.editorGen
		s.syncNodeStudioSelection()
		if ns.editorGen != before {
			s.bumpNS()
		}
	})
	ui.Shortcut(ui.Cmd, ui.KeyS, func() {
		if !c.FocusTakesText() && ns.loadedID != "" {
			s.saveCurrentNodePlugin()
		}
	})

	hasPlugins := func() bool { _ = wrx.dagRev.Get(); return len(d.plugins) > 0 }
	compactTab := ui.NewSignal(ns.compactTab)
	empty := s.dagPresence(&ns.emptyAnim, func() bool { return !hasPlugins() })
	root := ui.Row().Key("dag-node-studio-root").Style(
		style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip),
	)
	rootSize := root.Size()
	stageWidth := func() float32 {
		if w := rootSize.Get().Width; w > 0 {
			return w
		}
		return s.dagStageWidth()
	}
	root.Children(func() {
		// ── Pane 1 (248px): Node Plugin Library ──
		ui.Column().Key("ns-library-pane").Style(
			style.Width(func() float32 {
				switch {
				case stageWidth() < 760:
					return 176
				case stageWidth() < 1040:
					return 208
				default:
					return 248
				}
			}), style.Height(style.Fill), style.MinHeight(0), style.NoShrink(true), style.Overflow(style.Clip),
			style.Background(func() style.Color { return s.pal().Surface.Alpha(0.55) }),
			style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
			style.BorderWidth(0, 1, 0, 0),
		).Children(func() {
			ui.Row().Style(
				style.Width(style.Fill), style.Height(42), style.Padding(0, 12), style.Gap(6),
				style.Align(style.Center), style.NoShrink(true),
				style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
				style.BorderWidth(0, 0, 1, 0),
			).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "节点插件库"
					}
					return "Node Plugins"
				}).Style(style.FontSize(12.5), style.FontWeight(640), style.TextColor(func() style.Color { return s.pal().Text }), style.Grow(1), style.MinWidth(0), style.SingleLine(true), style.Ellipsis("…"))
				lobeBtn(s.pal, "ns-new-plugin-btn", func() string {
					if s.isZH() {
						return "新建"
					}
					return "New"
				}, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Plus(),
				}).OnClick(s.createNewNodePlugin)
			})

			// Quick search bar
			ui.Row().Style(style.Width(style.Fill), style.Padding(8, 10, 4, 10), style.NoShrink(true)).Children(func() {
				sBox := ui.Row().Style(style.Width(style.Fill), style.Height(27), style.Padding(0, 8), style.Gap(6), style.Align(style.Center))
				styleGlassField(sBox, s.pal, nil)
				phFn := func() string {
					if s.isZH() {
						return "筛选节点插件…"
					}
					return "Filter plugins…"
				}
				sBox.Children(func() {
					ui.Icon(kubai.Search()).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
					in := glassTextInput(s.pal, wrx.nsSearch)
					in.Placeholder(phFn)
					in.OnChange(func() {
						ns.search = wrx.nsSearch.Peek()
					})
					in.Key("ns-search-in").Label(phFn).FocusRing(false).Style(
						style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
						style.Grow(1), style.MinWidth(0), style.FontSize(11.5),
						style.TextColor(func() style.Color { return s.pal().Text }),
					)
				})
			})

			ui.ScrollView().Key("ns-list-scroll").Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Padding(4, scrollbarCompactGutter, 10, 8)).Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(3)).Children(func() {
					ui.Dynamic(func() {
						_ = wrx.nsRev.Get()
						_ = wrx.dagRev.Get()
						q := strings.ToLower(strings.TrimSpace(wrx.nsSearch.Get()))
						if len(d.plugins) == 0 {
							ui.Text(s.trPairSig("No node plugins yet. Click + New to create one.", "暂无节点插件，点击上方「+ 新建」创建。")).
								Style(style.FontSize(11), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Padding(12, 8))
						}
						for _, plug := range d.plugins {
							np := plug
							if q != "" && !strings.Contains(strings.ToLower(np.Name), q) &&
								!strings.Contains(strings.ToLower(np.ID), q) &&
								!strings.Contains(strings.ToLower(np.Category), q) {
								continue
							}
							isAct := func() bool {
								_ = wrx.nsRev.Get()
								return np.ID == ns.loadedID
							}
							hov := ui.NewSignal(false)
							vis0 := resolveDAGKindVisual(np.Category, s.palPeek())
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(2)).Children(func() {
								item := ui.ButtonBase().Key("ns-item-"+np.ID).Label(np.Name).Style(
									style.Grow(1), style.MinWidth(0), style.Padding(8, 9), style.Gap(5), style.Radius(9),
									style.Direction(style.Vertical), style.Align(style.Start), style.Cursor(style.CursorPointer),
									style.BorderWidth(1),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										if isAct() {
											return style.Of(style.Background(p.SurfaceRaised), style.BorderColor(p.Accent.Alpha(0.55)))
										}
										if hov.Get() {
											return style.Of(style.Background(p.SurfaceHover), style.BorderColor(p.BorderSubtle))
										}
										return style.Of(style.Background(style.Transparent), style.BorderColor(style.Transparent))
									}),
								)
								item.OnHover(func(in bool) { hov.Set(in) })
								item.Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
										ui.Box().Style(
											style.Width(19), style.Height(19), style.Radius(5),
											style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
											style.Background(func() style.Color { return resolveDAGKindVisual(np.Category, s.pal()).color.Alpha(0.16) }),
										).Children(func() {
											ui.Icon(vis0.icon).Style(style.FontSize(11), style.TextColor(func() style.Color {
												return resolveDAGKindVisual(np.Category, s.pal()).color
											}))
										})
										ui.Text(np.Name).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
										rk := np.Runner.Kind
										if rk == "" {
											rk = "node"
										}
										ui.Row().Style(
											style.Height(16), style.Padding(0, 5), style.Radius(4.5),
											style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
											style.Background(func() style.Color { return resolveDAGKindVisual(np.Category, s.pal()).color.Alpha(0.14) }),
										).Children(func() {
											ui.Text(rk).Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontSize(9.5), style.FontWeight(620),
												style.TextColor(func() style.Color { return resolveDAGKindVisual(np.Category, s.pal()).color }),
												style.SingleLine(true),
											)
										})
									})
									ui.Text(func() string {
										pathTag := "nodes/" + np.ID + "/node.json"
										if !np.Builtin {
											if s.isZH() {
												pathTag += " · 自定义"
											} else {
												pathTag += " · custom"
											}
										}
										return pathTag
									}).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(10),
										style.TextColor(func() style.Color { return s.pal().TextSubtle }),
										style.SingleLine(true), style.Ellipsis("…"),
									)
								}).OnClick(func() {
									s.loadPluginIntoNodeStudio(np)
								})
								liquidContextMenu(item, func() []overlay.MenuItem {
									return []overlay.MenuItem{{Key: "delete", Label: s.trPair("Delete Node Plugin", "删除此节点插件"), Icon: kubai.Trash2(), Danger: true}}
								}, s.pal, s.themeWaveActive, func(key string) {
									if key == "delete" {
										s.deleteNodePluginByID(np.ID)
									}
								})
								s.wbGhostIconBtn("ns-item-del-"+np.ID, s.trPairSig("Delete node plugin", "删除节点插件"), func() *ui.SVG { return kubai.X() }, nil, true).
									OnClick(func() { s.deleteNodePluginByID(np.ID) })
							})
						}
					})
				})
			})
		})

		ui.Show(hasPlugins, func() {
			ui.Show(func() bool { return stageWidth() >= 920 }, func() {
				s.renderNodeStudioFormPane()
				ui.Column().Key("ns-code-pane").Style(
					style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(style.Fill), style.MinHeight(0), style.Overflow(style.Clip),
				).Children(func() { s.renderNodeStudioCodePane(true) })
			}, func() {
				host := ui.Column().Key("ns-compact-workspace").Style(
					style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(style.Fill), style.MinHeight(0), style.Overflow(style.Clip),
				)
				host.Children(func() {
					ui.Row().Key("ns-compact-header").Style(style.Width(style.Fill), style.MinHeight(42), style.Padding(4, 8),
						style.Gap(6), style.Align(style.Center), style.Wrap(true), style.NoShrink(true),
						style.Background(func() style.Color { return s.pal().Surface.Alpha(0.55) }),
						style.BorderWidth(0, 0, 1, 0), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
					).Children(func() {
						s.nodeStudioTabs("ns-compact-tabs", [2]string{"ns-compact-tab-form", "ns-compact-tab-code"},
							[2]func() string{s.trPairSig("Schema", "参数配置"), s.trPairSig("Code", "脚本源码")},
							70, compactTab.Get, func(tab int) {
								ns.compactTab = tab
								compactTab.Set(tab)
							})
						ui.Spacer()
						s.renderNodeStudioActions(true)
					})
					body := ui.Column().Key("ns-compact-body").Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Overflow(style.Clip))
					s.revealDAGEditorSection(body, compactTab.Get)
					body.Children(func() {
						ui.Show(func() bool { return compactTab.Get() == 1 }, func() {
							s.renderNodeStudioCodePane(false)
						}, s.renderNodeStudioFormPane)
					})
				})
			})
		}, func() { s.renderNodeStudioEmpty(empty) })
	})
}

func (s *desktop) renderNodeStudioEmpty(presence *ui.Memo[presenceFrame]) {
	ui.Box().Key("ns-empty-host").Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(style.Fill), style.Padding(16),
		style.Align(style.Center), style.Justify(style.Center), style.Overflow(style.Clip)).Children(func() {
		card := ui.Column().Key("ns-empty-card").Style(style.Width(style.Fill), style.MaxWidth(420), style.Padding(22, 24),
			style.Gap(14), style.Radius(16), style.Align(style.Center), dagPresenceStyle(presence, 0, 12, 0.04),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.PanelOpaque), style.BorderWidth(1), style.BorderColor(p.Border),
					style.Shadow(style.BoxShadow{Y: 14, Blur: 34, Color: p.Shadow.Alpha(0.20)}))
			}),
		)
		card.Children(func() {
			ui.Icon(kubai.Blocks()).Style(style.FontSize(22), style.TextColor(func() style.Color { return s.pal().Accent }))
			ui.Text(s.trPairSig("No Node Plugins Yet", "暂无节点插件")).Style(style.FontSize(15), style.FontWeight(650),
				style.TextColor(func() style.Color { return s.pal().Text }), style.TextAlign(style.Center))
			ui.Text(s.trPairSig("Create reusable Agent, Shell, or Human Gate node plugins.", "创建属于你的可复用 Agent、Shell 脚本或人工审批节点插件。")).
				Style(style.FontSize(12), style.LineHeight(1.5), style.TextAlign(style.Center), style.TextColor(func() style.Color { return s.pal().TextMuted }))
			lobeBtn(s.pal, "ns-empty-new-btn", s.trPairSig("Create Node Plugin", "新建节点插件"),
				btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Plus()}).OnClick(s.createNewNodePlugin)
			ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(6), style.Justify(style.Center)).Children(func() {
				for _, kind := range []struct{ id, en, zh string }{
					{"agent", "+ Agent Node", "+ AI Agent 节点"},
					{"exec", "+ Shell Script", "+ Shell 脚本节点"},
					{"human", "+ Human Gate", "+ 人工审批门禁"},
				} {
					lobeBtn(s.pal, "ns-empty-kind-"+kind.id, s.trPairSig(kind.en, kind.zh),
						btnOpts{Variant: action.Default, Size: ltheme.Small}).OnClick(func() { s.createNewNodePluginKind(kind.id) })
				}
			})
		})
	})
}

func (s *desktop) renderNodeStudioFormPane() {
	ns, wrx := &s.workbench.dag.ns, s.wbRx()
	ui.Column().Key("ns-form-pane").Style(
		style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(style.Fill), style.MinHeight(0), style.Overflow(style.Clip),
		style.BorderWidth(0, 1, 0, 0), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Height(42), style.Padding(0, 14), style.Gap(8), style.Align(style.Center),
			style.NoShrink(true), style.Background(func() style.Color { return s.pal().Surface.Alpha(0.45) }),
			style.BorderWidth(0, 0, 1, 0), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		).Children(func() {
			ui.Icon(kubai.Sliders()).Style(style.FontSize(13), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
			ui.Text(s.trPairSig("Declarative Schema & Sandbox", "节点声明、沙盒与参数表单设计器")).Style(
				style.FontSize(12.5), style.FontWeight(630), style.TextColor(func() style.Color { return s.pal().Text }),
				style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
			)
		})
		ui.ScrollView().Key("ns-form-scroll").Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Padding(12, 14, 24, 14)).Children(func() {
			ui.DynamicOn(func() string { _ = wrx.nsRev.Get(); return ns.loadedID }, func(string) {
				s.renderNodeStudioFormBody()
			})
		})
	})
}

func (s *desktop) renderNodeStudioActions(compact bool) {
	ns := &s.workbench.dag.ns
	test := s.trPairSig("Test", "试跑")
	if compact {
		s.wbGhostIconBtn("ns-test-btn", test, func() *ui.SVG { return kubai.Zap() }, nil, false).OnClick(s.testCurrentNodePlugin)
	} else {
		s.wbLiquidPillBtn("ns-test-btn", test, kubai.Zap(), nil, false, false).OnClick(s.testCurrentNodePlugin)
	}
	lobeBtn(s.pal, "ns-save-btn", s.trPairSig("Save", "保存节点"), btnOpts{
		Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Save(),
		LoadingFn: func() bool { _ = s.wbRx().nsRev.Get(); return ns.saving },
	}).OnClick(s.saveCurrentNodePlugin)
	s.wbGhostIconBtn("ns-del-btn", s.trSig("Delete"), func() *ui.SVG { return kubai.Trash2() }, nil, true).OnClick(s.deleteCurrentNodePlugin)
}

func (s *desktop) nodeStudioTabs(key string, keys [2]string, labels [2]func() string, width float32, current func() int, selectTab func(int)) {
	g := liquidSegmentGeom{SegW: width, SegH: 24, Gap: 2, PadX: 2.5, Stretch: 0.12, Squeeze: 0.05}
	track := ui.Row().Key(key).Role(ui.RoleTabList).FocusGroup(ui.Horizontal).Style(
		style.Height(g.SegH+5), style.Padding(2.5, g.PadX), style.Gap(g.Gap), style.Radius(radiusPill),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, border := glassChoiceTrackColors(p)
			return style.Of(style.Background(bg), style.BorderColor(border))
		}),
	)
	animateLiquidSegmentThumb(track, s.pal, func() float32 { return float32(current()) }, g, func() bool {
		return s.reduceMotion() || s.themeWaveActive() || s.pal().InstantTransition
	}, nil)
	track.Children(func() {
		for i, label := range labels {
			selected := func() bool { return current() == i }
			ui.ButtonBase().Key(keys[i]).Role(ui.RoleTab).Label(label).AccessSelected(selected).Style(
				style.Width(g.SegW), style.Height(g.SegH), style.Radius(radiusPill), style.Align(style.Center),
				style.Justify(style.Center), style.Cursor(style.CursorPointer), style.NoShrink(true),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(uiMotionTransition(p, s.reduceMotion()), style.Hover(style.Background(settingsGlassHoverBg(p))))
				}),
			).Children(func() {
				ui.Text(label).Style(style.FontSize(11), style.FontWeight(570), style.SingleLine(true), style.Ellipsis("…"),
					style.TextColor(func() style.Color {
						p := s.pal()
						if selected() {
							return p.Text
						}
						return p.TextMuted
					}))
			}).OnClick(func() { selectTab(i) })
		}
	})
}

func (s *desktop) revealDAGEditorSection(host ui.Element, order func() int) {
	progress := ui.NewAnimated(1, ui.Animation{Duration: uiMotionDur, Ease: easeOutCubic})
	direction := ui.NewSignal[float32](0)
	initialized := false
	ui.Watch(order, func(index, prev int) {
		if !initialized {
			initialized = true
			return
		}
		if s.reduceMotionPeek() || s.themeWaveActivePeek() || s.palPeek().InstantTransition {
			progress.Jump(1)
			return
		}
		if index > prev {
			direction.Set(1)
		} else {
			direction.Set(-1)
		}
		progress.Jump(0)
		progress.Set(1)
	})
	applyDirectionalRevealReactive(host, progress.Get, direction.Get, func() bool { return true }, 16)
}

func (s *desktop) renderNodeStudioCodePane(showActions bool) {
	c := ui.Current()
	ns, wrx := &s.workbench.dag.ns, s.wbRx()
	mode := func() int {
		_ = wrx.nsRev.Get()
		if ns.jsonMode {
			return 1
		}
		return 0
	}
	ui.Row().Style(style.Width(style.Fill), style.MinHeight(42), style.Padding(4, 12), style.Gap(6), style.Align(style.Center),
		style.Wrap(true), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		style.Background(func() style.Color { return s.pal().Surface.Alpha(0.55) }),
	).Children(func() {
		s.nodeStudioTabs("ns-code-mode-track", [2]string{"ns-tab-script", "ns-tab-json"},
			[2]func() string{s.trPairSig("Script", "脚本 / Prompt"), func() string { return "node.json" }},
			82, mode, func(index int) {
				jsonMode := index == 1
				if ns.jsonMode == jsonMode {
					return
				}
				if err := s.collectNodeStudioFormIntoEditing(); err != nil {
					ns.msg, ns.msgErr = "JSON: "+err.Error(), true
					s.bumpNS()
					return
				}
				ns.jsonMode = jsonMode
				if jsonMode {
					raw, _ := json.MarshalIndent(ns.editing, "", "  ")
					s.resetNodeStudioCodeEditor(string(raw)+"\n", "node.json")
				} else {
					s.resetNodeStudioCodeEditor(ns.editing.ScriptBody, ns.editing.ScriptName)
				}
				s.bumpNS()
			})
		if showActions {
			ui.Spacer()
			s.renderNodeStudioActions(false)
		}
	})

	// Sleek IDE Breadcrumb & Filename Bar
	ui.Row().Style(
		style.Width(style.Fill), style.Height(30), style.Padding(0, 12), style.Gap(6),
		style.Align(style.Center), style.NoShrink(true),
		style.Background(func() style.Color { return s.pal().Surface.Alpha(0.32) }),
		style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		style.BorderWidth(0, 0, 1, 0),
	).Children(func() {
		ui.Icon(kubai.FileText()).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
		ui.Text(func() string {
			_ = wrx.nsRev.Get()
			return "nodes/" + ns.editing.ID + "/"
		}).Style(
			style.Font(func() string { return s.pal().CodeFont }),
			style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }),
			style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0),
		)
		ui.DynamicOn(func() string {
			_ = wrx.nsRev.Get()
			return fmt.Sprintf("%s|%v", ns.loadedID, ns.jsonMode)
		}, func(_ string) {
			if ns.jsonMode {
				ui.Text("node.json").Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11), style.FontWeight(600),
					style.TextColor(func() style.Color { return s.pal().Text }),
					style.SingleLine(true),
				)
			} else {
				scriptSig := ui.NewSignal(ns.editing.ScriptName)
				fBox := ui.Row().Style(style.Width(132), style.MinWidth(68), style.Shrink(1), style.Height(22), style.Padding(0, 7), style.Align(style.Center))
				styleGlassField(fBox, s.pal, nil)
				fBox.Children(func() {
					in := glassTextInput(s.pal, scriptSig)
					in.Placeholder("entrypoint.sh")
					in.OnChange(func() {
						ns.editing.ScriptName = scriptSig.Peek()
						if ns.codeEditor != nil && ns.codeEditor.Buffer != nil {
							if lang := editor.LanguageFor(ns.editing.ScriptName); lang != nil {
								ns.codeEditor.Buffer.SetLanguage(lang)
								ns.codeEditor.Refresh()
							}
						}
					})
					in.Key("ns-script-name-"+ns.loadedID).Label("Script filename").FocusRing(false).Style(
						style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
						style.Grow(1), style.MinWidth(0),
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11),
						style.TextColor(func() style.Color { return s.pal().Text }),
					)
				})
			}
		})
		ui.Spacer()
		ui.Dynamic(func() {
			_ = wrx.nsRev.Get()
			if ns.msg == "" {
				return
			}
			msgErr := ns.msgErr
			ui.Text(ns.msg).Style(
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontSize(10.5),
				style.TextColor(func() style.Color {
					if msgErr {
						return s.pal().Danger
					}
					return s.pal().Success
				}),
				style.SingleLine(true), style.Ellipsis("…"),
			)
		})
	})

	type editorAppearance struct {
		p          palette
		native     *ui.Theme
		generation uint64
	}
	ui.WatchFunc(func() editorAppearance { return editorAppearance{s.pal(), c.Theme(), nsEditorGeneration(s)} }, func(config, _ editorAppearance) {
		if state := ns.codeEditor; state != nil {
			state.Font.Family = config.p.CodeFont
			theme := config.p.editorTheme(config.native)
			theme.Background = config.p.CodeBg
			theme.ActiveLine = config.p.Accent.Alpha(0.06)
			state.Theme = theme
			state.Refresh()
		}
	}, nil)
	editorWrap := ui.Column().Key("ns-code-editor-wrap").Style(style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip))
	s.revealDAGEditorSection(editorWrap, mode)
	editorWrap.Children(func() {
		ui.DynamicOn(func() uint64 { return nsEditorGeneration(s) }, func(uint64) {
			if ns.codeEditor != nil {
				editor.View(ns.codeEditor).Key("ns-code-editor-"+ns.loadedID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
			}
		})
	})
}

func nsEditorGeneration(s *desktop) uint64 {
	_ = s.wbRx().nsRev.Get()
	return s.workbench.dag.ns.editorGen
}

func (s *desktop) renderNodeStudioFormBody() {
	ns := &s.workbench.dag.ns
	wrx := s.wbRx()
	outputsRev := ui.NewSignal(uint64(0))
	mountsRev := ui.NewSignal(uint64(0))
	propsRev := ui.NewSignal(uint64(0))
	choiceRev := ui.NewSignal(uint64(0))

	ui.Column().Style(style.Width(style.Fill), style.Gap(12)).Children(func() {
		// Section 1: Identity & Category
		s.nsFormCard(func() string {
			if s.isZH() {
				return "1. 基础标识"
			}
			return "1. Identity"
		}, func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
				ui.Column().Style(style.Grow(1), style.Basis(0), style.MinWidth(0)).Children(func() {
					dagFieldBox(s.pal, "ns-id-"+ns.loadedID, func() string {
						if s.isZH() {
							return "插件 ID (目录名)"
						}
						return "Plugin ID"
					}, &ns.editing.ID, true, nil, nil)
				})
				ui.Column().Style(style.Width(86), style.NoShrink(true)).Children(func() {
					dagFieldBox(s.pal, "ns-ver-"+ns.loadedID, func() string {
						if s.isZH() {
							return "版本号"
						}
						return "Version"
					}, &ns.editing.Version, true, nil, nil)
				})
			})
			dagFieldBox(s.pal, "ns-name-"+ns.loadedID, func() string {
				if s.isZH() {
					return "节点显示名称"
				}
				return "Display Name"
			}, &ns.editing.Name, false, nil, nil)
			dagFieldBox(s.pal, "ns-desc-"+ns.loadedID, func() string {
				if s.isZH() {
					return "功能描述"
				}
				return "Description"
			}, &ns.editing.Description, false, nil, nil)

			// Category pills
			ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "节点分类"
					}
					return "Category"
				}).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(5)).Children(func() {
					for _, cat := range []struct{ id, zh, en string }{
						{"agent", "AI 角色", "Agent"},
						{"exec", "脚本工具", "Exec"},
						{"verification", "黑盒验收", "Blackbox"},
						{"judge", "门禁判断", "Judge"},
						{"trigger", "触发入口", "Trigger"},
						{"gate", "人工审批", "Gate"},
					} {
						ct := cat
						isAct := func() bool {
							_ = choiceRev.Get()
							_ = wrx.nsRev.Get()
							return ns.editing.Category == ct.id
						}
						lblFn := func() string {
							if s.isZH() {
								return ct.zh
							}
							return ct.en
						}
						vis0 := resolveDAGKindVisual(ct.id, s.palPeek())
						btn := ui.ButtonBase().Key("ns-cat-"+ct.id).Label(lblFn).Style(
							style.Height(24), style.Padding(0, 8), style.Gap(4.5), style.Radius(6.5),
							style.Align(style.Center), style.Cursor(style.CursorPointer),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								if isAct() {
									vis := resolveDAGKindVisual(ct.id, p)
									return style.Of(style.Background(vis.color.Alpha(0.16)), style.BorderColor(vis.color.Alpha(0.55)))
								}
								return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
							}),
						)
						fgFn := func() style.Color {
							p := s.pal()
							if isAct() {
								return resolveDAGKindVisual(ct.id, p).color
							}
							return p.TextMuted
						}
						btn.Children(func() {
							ui.Icon(vis0.icon).Style(style.FontSize(11), style.TextColor(fgFn), style.NoShrink(true))
							ui.Text(lblFn).Style(style.FontSize(11), style.FontWeight(560), style.TextColor(fgFn), style.SingleLine(true))
						}).OnClick(func() {
							ns.editing.Category = ct.id
							choiceRev.Set(choiceRev.Peek() + 1)
						})
					}
				})
			})
		})

		// Section 2: Ports
		s.nsFormCard(func() string {
			if s.isZH() {
				return "2. 输入桩与多分支输出桩 (Ports)"
			}
			return "2. Input & Output Ports"
		}, func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
				ui.Column().Style(style.Grow(1), style.Basis(0), style.MinWidth(0)).Children(func() {
					dagFieldBox(s.pal, "ns-in-"+ns.loadedID, func() string { return "Inputs" }, &ns.inputsDraft, true, nil, nil)
				})
				ui.Column().Style(style.Grow(1), style.Basis(0), style.MinWidth(0)).Children(func() {
					dagFieldBox(s.pal, "ns-out-"+ns.loadedID, func() string { return "Outputs" }, &ns.outputsDraft, true, func() {
						outputsRev.Set(outputsRev.Peek() + 1)
					}, nil)
				})
			})
			ui.Dynamic(func() {
				_ = outputsRev.Get()
				_ = choiceRev.Get()
				p := s.pal()
				if outs := splitCommaTrimmed(ns.outputsDraft); len(outs) > 0 {
					ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(4)).Children(func() {
						hue := resolveDAGKindVisual(ns.editing.Category, p).color
						for _, op := range outs {
							nebulaStatusPill(op, hue)
						}
					})
				}
			})
		})

		// Section 3: Runner & Sandbox Isolation
		s.nsFormCard(func() string {
			if s.isZH() {
				return "3. 执行器与沙盒挂载 (Runner & Sandbox)"
			}
			return "3. Runner & Sandbox"
		}, func() {
			// Runner kind
			ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(4), style.Align(style.Center)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "形态:"
					}
					return "Kind:"
				}).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Width(42))
				for _, rk := range []string{"exec", "agent", "jev", "human"} {
					k := rk
					isAct := func() bool {
						_ = choiceRev.Get()
						return ns.editing.Runner.Kind == k
					}
					btn := ui.ButtonBase().Key("ns-rkind-"+k).Label(k).Style(
						style.Height(23), style.Padding(0, 8), style.Radius(6),
						style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if isAct() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
						}),
					)
					btn.Children(func() {
						ui.Text(k).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontSize(10.5), style.FontWeight(600),
							style.TextColor(func() style.Color {
								if isAct() {
									return s.pal().Accent
								}
								return s.pal().TextMuted
							}),
							style.SingleLine(true),
						)
					}).OnClick(func() {
						ns.editing.Runner.Kind = k
						choiceRev.Set(choiceRev.Peek() + 1)
					})
				}
			})

			// Runtime
			ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(4), style.Align(style.Center)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "运行:"
					}
					return "Run:"
				}).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Width(42))
				for _, rt := range []string{"shell", "claude", "codex", "agy", "pi", "dim", "mude-1.0", "human"} {
					rID := rt
					isAct := func() bool {
						_ = choiceRev.Get()
						return ns.editing.Runner.Runtime == rID
					}
					btn := ui.ButtonBase().Key("ns-rrt-"+rID).Label(rID).Style(
						style.Height(23), style.Padding(0, 7), style.Radius(6),
						style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if isAct() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
						}),
					)
					btn.Children(func() {
						ui.Text(dagRunnerDisplayShort(rID)).Style(
							style.FontSize(10.5), style.FontWeight(560),
							style.TextColor(func() style.Color {
								if isAct() {
									return s.pal().Text
								}
								return s.pal().TextMuted
							}),
							style.SingleLine(true),
						)
					}).OnClick(func() {
						ns.editing.Runner.Runtime = rID
						choiceRev.Set(choiceRev.Peek() + 1)
					})
				}
			})

			// Sandbox Mode
			ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(4), style.Align(style.Center)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "沙盒:"
					}
					return "Mode:"
				}).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Width(42))
				for _, sm := range []string{"worktree", "container", "readonly", "host", "blackboard"} {
					m := sm
					isAct := func() bool {
						_ = choiceRev.Get()
						return ns.editing.Sandbox.Mode == m
					}
					btn := ui.ButtonBase().Key("ns-sb-"+m).Label(m).Style(
						style.Height(23), style.Padding(0, 7.5), style.Radius(6),
						style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if isAct() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
						}),
					)
					btn.Children(func() {
						ui.Text(m).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontSize(10.5), style.FontWeight(560),
							style.TextColor(func() style.Color {
								if isAct() {
									return s.pal().Accent
								}
								return s.pal().TextMuted
							}),
							style.SingleLine(true),
						)
					}).OnClick(func() {
						ns.editing.Sandbox.Mode = m
						choiceRev.Set(choiceRev.Peek() + 1)
					})
				}
			})

			dagFieldBox(s.pal, "ns-cmd-"+ns.loadedID, func() string {
				if s.isZH() {
					return "启动命令 (exec 节点有效)"
				}
				return "Entrypoint Command"
			}, &ns.cmdDraft, true, nil, nil)

			// Hardware passthrough switches
			ui.Row().Style(style.Width(style.Fill), style.Gap(16), style.Align(style.Center)).Children(func() {
				gpuLbl := func() string {
					if s.isZH() {
						return "GPU 渲染直通"
					}
					return "GPU (/dev/dri)"
				}
				audLbl := func() string {
					if s.isZH() {
						return "虚拟声卡"
					}
					return "Dummy Audio"
				}
				ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
					nebulaToggleSwitch(s.pal, "ns-gpu-sw", gpuLbl, func() bool {
						_ = choiceRev.Get()
						return ns.editing.Sandbox.GPU
					}, false, func(v bool) {
						ns.editing.Sandbox.GPU = v
						choiceRev.Set(choiceRev.Peek() + 1)
					})
					ui.Text(gpuLbl).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
				})
				ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
					nebulaToggleSwitch(s.pal, "ns-audio-sw", audLbl, func() bool {
						_ = choiceRev.Get()
						return ns.editing.Sandbox.DummyAudio
					}, false, func(v bool) {
						ns.editing.Sandbox.DummyAudio = v
						choiceRev.Set(choiceRev.Peek() + 1)
					})
					ui.Text(audLbl).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
				})
			})

			// Dynamic Mount Rules
			ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
					ui.Text(func() string {
						if s.isZH() {
							return "目录隔离挂载规则"
						}
						return "Mounts (rw / ro / deny)"
					}).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Grow(1))
					addM := func() string {
						if s.isZH() {
							return "+ 添加规则"
						}
						return "+ Mount"
					}
					ab := ui.ButtonBase().Key("ns-add-mount").Label(addM).Style(
						style.Height(21), style.Padding(0, 7), style.Radius(5.5),
						style.Align(style.Center), style.Justify(style.Center),
						style.Background(func() style.Color { return s.pal().Surface }),
						style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
						style.Cursor(style.CursorPointer),
					)
					ab.Children(func() {
						ui.Text(addM).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
					}).OnClick(func() {
						ns.editing.Sandbox.Mounts = append(ns.editing.Sandbox.Mounts, app.DAGNodeMount{Path: "src", Access: "rw"})
						mountsRev.Set(mountsRev.Peek() + 1)
					})
				})
				ui.DynamicOn(mountsRev.Get, func(_ uint64) {
					for i := range ns.editing.Sandbox.Mounts {
						idx := i
						pathSig := ui.NewSignal(ns.editing.Sandbox.Mounts[idx].Path)
						accSig := ui.NewSignal(ns.editing.Sandbox.Mounts[idx].Access)
						ui.Row().Key(fmt.Sprintf("ns-mnt-%s-%d", ns.loadedID, idx)).Style(style.Width(style.Fill), style.Gap(5), style.Align(style.Center)).Children(func() {
							pBox := ui.Row().Style(style.Grow(1), style.Height(27), style.Padding(0, 8), style.Align(style.Center))
							styleGlassField(pBox, s.pal, nil)
							pBox.Children(func() {
								in := glassTextInput(s.pal, pathSig)
								in.Placeholder("src / tests")
								in.OnChange(func() {
									if idx < len(ns.editing.Sandbox.Mounts) {
										ns.editing.Sandbox.Mounts[idx].Path = pathSig.Peek()
									}
								})
								in.Key(fmt.Sprintf("ns-mnt-path-%s-%d", ns.loadedID, idx)).Label("Mount path").FocusRing(false).Style(
									style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
									style.Grow(1), style.MinWidth(0),
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(11),
									style.TextColor(func() style.Color { return s.pal().Text }),
								)
							})
							for _, acc := range []string{"rw", "ro", "deny"} {
								a := acc
								colFn := func() style.Color {
									p := s.pal()
									switch a {
									case "deny":
										return p.Danger
									case "ro":
										return p.Info
									default:
										return p.Accent
									}
								}
								ab := ui.ButtonBase().Key(fmt.Sprintf("ns-mnt-acc-%d-%s", idx, a)).Label(a).Style(
									style.Height(25), style.Padding(0, 7), style.Radius(6),
									style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
									style.BorderWidth(1),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										if accSig.Get() == a {
											c := colFn()
											return style.Of(style.Background(c.Alpha(0.16)), style.BorderColor(c.Alpha(0.5)))
										}
										return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
									}),
								)
								ab.Children(func() {
									ui.Text(a).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(10.5), style.FontWeight(620),
										style.TextColor(func() style.Color {
											if accSig.Get() == a {
												return colFn()
											}
											return s.pal().TextSubtle
										}),
										style.SingleLine(true),
									)
								}).OnClick(func() {
									if idx < len(ns.editing.Sandbox.Mounts) {
										ns.editing.Sandbox.Mounts[idx].Access = a
										accSig.Set(a)
									}
								})
							}
							db := ui.ButtonBase().Key(fmt.Sprintf("ns-mnt-del-%d", idx)).Label("Remove").Style(
								style.Width(24), style.Height(24), style.Radius(6),
								style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr { return style.Hover(style.Background(s.pal().DangerSurface)) }),
							)
							db.Children(func() {
								ui.Icon(kubai.X()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Danger }))
							}).OnClick(func() {
								if idx < len(ns.editing.Sandbox.Mounts) {
									ns.editing.Sandbox.Mounts = append(ns.editing.Sandbox.Mounts[:idx], ns.editing.Sandbox.Mounts[idx+1:]...)
									mountsRev.Set(mountsRev.Peek() + 1)
								}
							})
						})
					}
				})
			})
		})

		// Section 4: Properties Schema Designer
		s.nsFormCard(func() string {
			if s.isZH() {
				return "4. 节点配置表单设计器 (Properties)"
			}
			return "4. Properties Form Schema"
		}, func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "选中节点时自动渲染为配置表单并注入 KEPHAL_NODE_PROPS_JSON"
					}
					return "Exposed in Template Inspector via KEPHAL_NODE_PROPS_JSON"
				}).Style(style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Grow(1), style.SingleLine(true), style.Ellipsis("…"))
				addP := func() string {
					if s.isZH() {
						return "+ 添加参数"
					}
					return "+ Add Property"
				}
				ab := ui.ButtonBase().Key("ns-add-prop").Label(addP).Style(
					style.Height(22), style.Padding(0, 8), style.Radius(6),
					style.Align(style.Center), style.Justify(style.Center),
					style.Background(func() style.Color { return s.pal().Surface }),
					style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
					style.Cursor(style.CursorPointer),
				)
				ab.Children(func() {
					ui.Text(addP).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
				}).OnClick(func() {
					ns.editing.Properties = append(ns.editing.Properties, app.DAGNodeProperty{
						Name:    fmt.Sprintf("param_%d", len(ns.editing.Properties)+1),
						Label:   "参数标题",
						Type:    "string",
						Default: "",
					})
					propsRev.Set(propsRev.Peek() + 1)
				})
			})

			ui.DynamicOn(propsRev.Get, func(_ uint64) {
				for i := range ns.editing.Properties {
					idx := i
					initType := ns.editing.Properties[idx].Type
					if initType == "" {
						initType = "string"
					}
					typeSig := ui.NewSignal(initType)
					ui.Row().Key(fmt.Sprintf("ns-prop-%s-%d", ns.loadedID, idx)).Style(style.Width(style.Fill), style.Gap(5), style.Align(style.Center)).Children(func() {
						miniInput := func(subKey, ph, initVal string, mono bool, setVal func(string)) {
							sig := ui.NewSignal(initVal)
							b := ui.Row().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(27), style.Padding(0, 7), style.Align(style.Center))
							styleGlassField(b, s.pal, nil)
							b.Children(func() {
								in := glassTextInput(s.pal, sig)
								in.Placeholder(ph)
								in.OnChange(func() {
									setVal(sig.Peek())
								})
								attrs := []style.Attr{
									style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
									style.Grow(1), style.MinWidth(0), style.FontSize(11),
									style.TextColor(func() style.Color { return s.pal().Text }),
								}
								if mono {
									attrs = append(attrs, style.Font(func() string { return s.pal().CodeFont }))
								}
								in.Key(subKey).Label(ph).FocusRing(false).Style(attrs...)
							})
						}
						miniInput(fmt.Sprintf("ns-pk-%s-%d", ns.loadedID, idx), "name", ns.editing.Properties[idx].Name, true, func(v string) {
							if idx < len(ns.editing.Properties) {
								ns.editing.Properties[idx].Name = v
							}
						})
						miniInput(fmt.Sprintf("ns-pl-%s-%d", ns.loadedID, idx), "label", ns.editing.Properties[idx].Label, false, func(v string) {
							if idx < len(ns.editing.Properties) {
								ns.editing.Properties[idx].Label = v
							}
						})
						// Cycle type pill (string -> number -> boolean -> file)
						tb := ui.ButtonBase().Key(fmt.Sprintf("ns-pt-%d", idx)).Label(typeSig).Style(
							style.Height(26), style.Width(58), style.Radius(6),
							style.Align(style.Center), style.Justify(style.Center),
							style.Background(func() style.Color { return s.pal().AccentSurface }),
							style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.35) }),
							style.Cursor(style.CursorPointer),
						)
						tb.Children(func() {
							ui.Text(typeSig).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(10), style.FontWeight(600),
								style.TextColor(func() style.Color { return s.pal().Accent }),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							if idx >= len(ns.editing.Properties) {
								return
							}
							var next string
							switch ns.editing.Properties[idx].Type {
							case "string", "":
								next = "number"
							case "number":
								next = "boolean"
							case "boolean":
								next = "file"
							default:
								next = "string"
							}
							ns.editing.Properties[idx].Type = next
							typeSig.Set(next)
						})
						miniInput(fmt.Sprintf("ns-pd-%s-%d", ns.loadedID, idx), "default", ns.editing.Properties[idx].Default, true, func(v string) {
							if idx < len(ns.editing.Properties) {
								ns.editing.Properties[idx].Default = v
							}
						})
						db := ui.ButtonBase().Key(fmt.Sprintf("ns-pdel-%d", idx)).Label("Remove").Style(
							style.Width(24), style.Height(24), style.Radius(6),
							style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr { return style.Hover(style.Background(s.pal().DangerSurface)) }),
						)
						db.Children(func() {
							ui.Icon(kubai.X()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Danger }))
						}).OnClick(func() {
							if idx < len(ns.editing.Properties) {
								ns.editing.Properties = append(ns.editing.Properties[:idx], ns.editing.Properties[idx+1:]...)
								propsRev.Set(propsRev.Peek() + 1)
							}
						})
					})
				}
			})
		})
	})
}

func (s *desktop) nsFormCard(title func() string, body func()) {
	ui.Column().Style(
		style.Width(style.Fill), style.Padding(12, 14), style.Gap(9), style.Radius(11),
		style.Background(func() style.Color { return s.pal().SurfaceRaised }),
		style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
	).Children(func() {
		ui.Text(title).Style(style.FontSize(12), style.FontWeight(640), style.TextColor(func() style.Color { return s.pal().Text }))
		body()
	})
}
