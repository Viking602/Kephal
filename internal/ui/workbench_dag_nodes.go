package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/ui/kubai"
)

type dagNodeStudioState struct {
	search       string
	activePluginID string
	loadedID     string
	editing      app.DAGNodePlugin
	inputsDraft  string
	outputsDraft string
	cmdDraft     string
	jsonMode     bool
	codeEditor   *editor.State
	editorLang   string
	msg            string
	msgErr         bool
	saving         bool
	emptyAnim      presenceAnim
	compactTab     int
	compactTabAnim settingsRevealAnim
	codeModeAnim   settingsRevealAnim
}

func (s *desktop) loadPluginIntoNodeStudio(np app.DAGNodePlugin) {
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

func (s *desktop) resetNodeStudioCodeEditor(content, filename string) {
	ns := &s.workbench.dag.ns
	buf := editor.NewBuffer(content)
	if lang := editor.LanguageFor(filename); lang != nil {
		buf.SetLanguage(lang)
	}
	ns.codeEditor = &editor.State{
		Buffer:   buf,
		Font:     ui.Font{Family: s.codeFontFamily(), Size: 12.5},
		SoftWrap: true,
	}
	ns.editorLang = filename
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
	ts := time.Now().Unix() % 10000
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
		return
	}
	if ns.editing.ID == "" {
		if s.isZH() {
			ns.msg = "节点插件 ID 不能为空"
		} else {
			ns.msg = "Plugin ID is required"
		}
		ns.msgErr = true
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
		return
	}
	ns.saving = true
	var out app.DAGPluginSaveResult
	s.call("dag.plugin.save", ns.editing, &out, func(err error) {
		ns.saving = false
		if err != nil {
			ns.msg = err.Error()
			ns.msgErr = true
			return
		}
		d.plugins = out.Nodes
		if out.Node.ID != "" {
			s.loadPluginIntoNodeStudio(out.Node)
			ns.msg = fmt.Sprintf("✓ nodes/%s/node.json", out.Node.ID)
			ns.msgErr = false
			s.pushSaveToast("已保存节点插件 · " + out.Node.Name)
		}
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
	// Optimistically remove immediately from UI state so deletion never looks stuck or fake.
	kept := make([]app.DAGNodePlugin, 0, len(d.plugins))
	for _, np := range d.plugins {
		if np.ID != delID {
			kept = append(kept, np)
		}
	}
	d.plugins = kept
	if ns.loadedID == delID || ns.editing.ID == delID || len(d.plugins) == 0 {
		if len(d.plugins) > 0 {
			s.loadPluginIntoNodeStudio(d.plugins[0])
		} else {
			s.clearNodeStudioEditor()
		}
	}
	if s.writes == nil || !s.connected {
		if s.isZH() {
			s.pushSaveToast("已删除节点插件")
		} else {
			s.pushSaveToast("Node plugin deleted")
		}
		return
	}
	var out app.DAGPluginSaveResult
	s.call("dag.plugin.delete", app.DAGDeleteParams{ID: delID}, &out, func(err error) {
		if err == nil {
			d.plugins = out.Nodes
			if len(d.plugins) > 0 {
				stillLoaded := false
				for _, np := range d.plugins {
					if np.ID == ns.loadedID {
						stillLoaded = true
						break
					}
				}
				if !stillLoaded {
					s.loadPluginIntoNodeStudio(d.plugins[0])
				}
			} else {
				s.clearNodeStudioEditor()
			}
			if s.isZH() {
				s.pushSaveToast("已删除节点插件")
			} else {
				s.pushSaveToast("Node plugin deleted")
			}
		}
	})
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

func (s *desktop) renderNativeDAGNodeStudio(c *ui.Context, p palette) {
	s.ensureDAGStudioDefaults()
	d := &s.workbench.dag
	ns := &d.ns
	zh := s.isZH()
	reduceMotion := s.reduceMotion(c)
	pr3Tr := pr3ElementTransition(p, reduceMotion)

	// Ensure a plugin is loaded into the form when plugins exist.
	if len(d.plugins) > 0 {
		targetID := ns.activePluginID
		if targetID == "" {
			targetID = d.plugins[0].ID
		}
		if ns.loadedID != targetID {
			var chosen *app.DAGNodePlugin
			for i := range d.plugins {
				if d.plugins[i].ID == targetID {
					chosen = &d.plugins[i]
					break
				}
			}
			if chosen == nil {
				chosen = &d.plugins[0]
			}
			s.loadPluginIntoNodeStudio(*chosen)
		}
	} else if ns.loadedID != "" {
		s.clearNodeStudioEditor()
	}

	if !c.FocusTakesText() && len(d.plugins) > 0 && c.Shortcut(ui.Cmd, ui.KeyS) {
		s.saveCurrentNodePlugin()
	}

	stageW := s.dagStageWidth(c)
	libW := float32(248)
	if stageW < 760 {
		libW = 176
	} else if stageW < 1040 {
		libW = 208
	}
	bypassAnim := s.themeWave.active || p.Transition.Duration < 0

	ui.Row(c.Key("dag-node-studio-root")).Grow(1).Fill().MinWidth(0).MinHeight(0).Clip().Children(func() {
		// ── Pane 1 (Responsive 176..248px): Node Plugin Library ──
		ui.Column(c.Key("ns-library-pane")).Width(libW).FillHeight().MinHeight(0).Shrink(0).Clip().
			Background(p.Surface.Alpha(0.55)).BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Row(c).FillWidth().Height(42).Padding(0, 12).Gap(6).AlignItems(ui.Center).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				hdr := "Node Plugins"
				newLbl := "New"
				if zh {
					hdr = "节点插件库"
					newLbl = "新建"
				}
				ui.Text(c, hdr).FontSize(12.5).FontWeight(640).TextColor(p.Text).Grow(1).SingleLine()
				lobeBtn(c, p, "ns-new-plugin-btn", newLbl, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Plus(),
				}).OnClick(s.createNewNodePlugin)
			})

			// Quick search bar
			ui.Row(c).FillWidth().Padding(8, 10, 4, 10).Shrink(0).Children(func() {
				sBox := ui.Row(c).FillWidth().Height(27).Padding(0, 8).Gap(6).AlignItems(ui.Center)
				styleGlassField(sBox, p, false)
				ph := "Filter plugins…"
				if zh {
					ph = "筛选节点插件…"
				}
				sBox.Children(func() {
					ui.Icon(c, kubai.Search()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
					glassTextInput(c.Key("ns-search"), p, &ns.search).
						Placeholder(ph).PlaceholderColor(p.TextSubtle).
						Label(ph).Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
				})
			})

			q := strings.ToLower(strings.TrimSpace(ns.search))
			ui.Scroll(c.Key("ns-list-scroll")).Grow(1).MinHeight(0).FillWidth().Padding(4, scrollbarCompactGutter, 10, 8).Children(func() {
				ui.Column(c).FillWidth().Gap(3).Children(func() {
					if len(d.plugins) == 0 {
						emptyTxt := "No node plugins yet. Click + New to create one."
						if zh {
							emptyTxt = "暂无节点插件，点击上方「+ 新建」创建。"
						}
						ui.Text(c, emptyTxt).FontSize(11).LineHeight(1.45).TextColor(p.TextSubtle).Padding(12, 8)
					}
					for _, plug := range d.plugins {
						np := plug
						if q != "" && !strings.Contains(strings.ToLower(np.Name), q) &&
							!strings.Contains(strings.ToLower(np.ID), q) &&
							!strings.Contains(strings.ToLower(np.Category), q) {
							continue
						}
						active := np.ID == ns.loadedID
						vis := resolveDAGKindVisual(np.Category, p)
						delClicked := false
						item := ui.ButtonBase(c.Key("ns-item-" + np.ID)).Label(np.Name).
							FillWidth().Padding(8, 9).Gap(5).Radius(9).Column().AlignItems(ui.Start).Cursor(ui.CursorPointer).Transition(pr3Tr)
						if active {
							item.Background(p.SurfaceRaised).Border(1, p.Accent.Alpha(0.55))
						} else if item.Hovered() {
							item.Background(p.SurfaceHover).Border(1, p.BorderSubtle)
						} else {
							item.Background(ui.Transparent).Border(1, ui.Transparent)
						}
						itemHov := item.Hovered()
						item.Children(func() {
							ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Box(c).Size(19, 19).Radius(5).Center().Shrink(0).Background(vis.color.Alpha(0.16)).Children(func() {
									ui.Icon(c, vis.icon).FontSize(11).TextColor(vis.color)
								})
								ui.Text(c, np.Name).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								rk := np.Runner.Kind
								if rk == "" {
									rk = "node"
								}
								ui.Row(c).Height(16).Padding(0, 5).Radius(4.5).Center().Shrink(0).Background(vis.color.Alpha(0.14)).Children(func() {
									ui.Text(c, rk).Font(p.CodeFont).FontSize(9.5).FontWeight(620).TextColor(vis.color).SingleLine()
								})
								delTip := "Delete node plugin"
								if zh {
									delTip = "删除节点插件"
								}
								delRowBtn := ui.ButtonBase(c.Key("ns-item-del-" + np.ID)).Label(delTip).
									Size(18, 18).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
								delFg := p.TextSubtle.Alpha(0.50)
								if itemHov || active {
									delFg = p.TextSubtle
								}
								if delRowBtn.Hovered() {
									delRowBtn.Background(p.DangerSurface)
									delFg = p.Danger
								}
								delRowBtn.Children(func() {
									ui.Icon(c, kubai.X()).FontSize(10.5).TextColor(delFg)
								})
								if delRowBtn.Clicked() {
									delClicked = true
									s.deleteNodePluginByID(np.ID)
								}
							})
							pathTag := "nodes/" + np.ID + "/node.json"
							ui.Text(c, pathTag).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
						if item.Clicked() && !delClicked {
							s.loadPluginIntoNodeStudio(np)
						}
						delMenuLbl := "Delete Node Plugin"
						if zh {
							delMenuLbl = "删除此节点插件"
						}
						if liquidContextMenu(c, item, func() []overlay.MenuItem {
							return []overlay.MenuItem{{Key: "delete", Label: delMenuLbl, Icon: kubai.Trash2(), Danger: true}}
						}, p, s.themeWave.active) == "delete" {
							s.deleteNodePluginByID(np.ID)
						}
					}
				})
			})
		})

		// Empty Node Plugin Studio state when user has 0 saved node plugins.
		emptyProg, emptyVis := ns.emptyAnim.eval(
			c,
			len(d.plugins) == 0,
			pr3MotionDur,
			reduceMotion,
			s.themeWave.active || p.Transition.Duration < 0,
		)
		if len(d.plugins) == 0 {
			if emptyVis {
				ui.Box(c.Key("ns-empty-host")).Grow(1).Basis(0).FillHeight().MinWidth(0).MinHeight(0).Padding(16).Center().Clip().Children(func() {
					card := ui.Column(c.Key("ns-empty-card")).FillWidth().MaxWidth(420).Padding(22, 24).Gap(14).Radius(16).
						AlignItems(ui.Center).
						Background(p.PanelOpaque).Border(1, p.Border).Shadow(0, 14, 34, 0, p.Shadow.Alpha(0.20))
					if emptyProg < 0.999 {
						sc := 0.96 + 0.04*emptyProg
						card.Translate(0, (1-emptyProg)*12).Scale(sc, sc).Opacity(emptyProg)
					}
					card.Children(func() {
						ui.Box(c).Size(44, 44).Radius(12).Center().
							Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.30)).Children(func() {
							ui.Icon(c, kubai.Blocks()).FontSize(20).TextColor(p.Accent)
						})
						title := "No Node Plugins Yet"
						sub := "Create your own reusable Agent, Shell, or Human Gate node plugins. All saved plugins live under nodes/<id>/node.json and can be deleted anytime."
						ctaLbl := "Create Node Plugin"
						if zh {
							title = "暂无节点插件"
							sub = "创建属于你的可复用 Agent、Shell 脚本或人工审批节点插件。所有节点均保存在本地目录，随时可编辑与删除。"
							ctaLbl = "新建节点插件"
						}
						ui.Column(c).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
							ui.Text(c, title).FontSize(15).FontWeight(650).TextColor(p.Text).SingleLine()
							ui.Text(c, sub).FontSize(12).LineHeight(1.5).TextColor(p.TextMuted).TextAlign(ui.Center)
						})
						lobeBtn(c, p, "ns-empty-new-btn", ctaLbl, btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Plus(),
						}).OnClick(s.createNewNodePlugin)

						ui.Row(c).FillWidth().Wrap().Gap(6).Justify(ui.Center).Children(func() {
							for _, k := range []struct{ id, zh, en string }{
								{"agent", "+ AI Agent 节点", "+ Agent Node"},
								{"exec", "+ Shell 脚本节点", "+ Shell Script"},
								{"human", "+ 人工审批门禁", "+ Human Gate"},
							} {
								item := k
								lbl := item.en
								if zh {
									lbl = item.zh
								}
								btn := ui.ButtonBase(c.Key("ns-empty-quick-"+item.id)).Label(lbl).
									Height(26).Padding(0, 10).Radius(7).Center().
									Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer).Transition(pr3Tr)
								if btn.Hovered() {
									btn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.45))
								}
								btn.Children(func() {
									ui.Text(c, lbl).FontSize(11).FontWeight(560).TextColor(p.Text).SingleLine()
								}).OnClick(func() { s.createNewNodePluginKind(item.id) })
							}
						})
					})
				})
			}
			return
		}

		renderFormScroll := func() {
			ui.Scroll(c.Key("ns-form-scroll")).Grow(1).MinHeight(0).FillWidth().Padding(12, 14, 24, 14).Children(func() {
				ui.Column(c).FillWidth().Gap(12).Children(func() {
					// Section 1: Identity & Category
					s.nsFormCard(c, p, func() string {
						if zh {
							return "1. 基础标识"
						}
						return "1. Identity"
					}(), func() {
						ui.Row(c).FillWidth().Gap(8).Children(func() {
							ui.Column(c).Grow(1).Basis(0).MinWidth(0).Children(func() {
								dagFieldBox(c, p, "ns-id-"+ns.loadedID, func() string {
									if zh {
										return "插件 ID (目录名)"
									}
									return "Plugin ID"
								}(), &ns.editing.ID, true, nil, nil)
							})
							ui.Column(c).Width(86).Shrink(0).Children(func() {
								dagFieldBox(c, p, "ns-ver-"+ns.loadedID, func() string {
									if zh {
										return "版本号"
									}
									return "Version"
								}(), &ns.editing.Version, true, nil, nil)
							})
						})
						dagFieldBox(c, p, "ns-name-"+ns.loadedID, func() string {
							if zh {
								return "节点显示名称"
							}
							return "Display Name"
						}(), &ns.editing.Name, false, nil, nil)
						dagFieldBox(c, p, "ns-desc-"+ns.loadedID, func() string {
							if zh {
								return "功能描述"
							}
							return "Description"
						}(), &ns.editing.Description, false, nil, nil)

						// Category pills
						ui.Column(c).FillWidth().Gap(4).Children(func() {
							lbl := "Category"
							if zh {
								lbl = "节点分类"
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
							ui.Row(c).FillWidth().Wrap().Gap(5).Children(func() {
								for _, cat := range []struct{ id, zh, en string }{
									{"agent", "AI 角色", "Agent"},
									{"exec", "脚本工具", "Exec"},
									{"verification", "黑盒验收", "Blackbox"},
									{"judge", "门禁判断", "Judge"},
									{"trigger", "触发入口", "Trigger"},
									{"gate", "人工审批", "Gate"},
								} {
									ct := cat
									active := ns.editing.Category == ct.id
									vis := resolveDAGKindVisual(ct.id, p)
									t := ct.en
									if zh {
										t = ct.zh
									}
									btn := ui.ButtonBase(c.Key("ns-cat-"+ct.id)).Label(t).
										Height(24).Padding(0, 8).Gap(4.5).Radius(6.5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
									if active {
										btn.Background(vis.color.Alpha(0.16)).Border(1, vis.color.Alpha(0.55))
									} else {
										btn.Background(p.Surface).Border(1, p.BorderSubtle)
									}
									fg := p.TextMuted
									if active {
										fg = vis.color
									}
									btn.Children(func() {
										ui.Icon(c, vis.icon).FontSize(11).TextColor(fg).Shrink(0)
										ui.Text(c, t).FontSize(11).FontWeight(560).TextColor(fg).SingleLine()
									}).OnClick(func() { ns.editing.Category = ct.id })
								}
							})
						})
					})

					// Section 2: Ports
					s.nsFormCard(c, p, func() string {
						if zh {
							return "2. 输入桩与多分支输出桩 (Ports)"
						}
						return "2. Input & Output Ports"
					}(), func() {
						ui.Row(c).FillWidth().Gap(8).Children(func() {
							ui.Column(c).Grow(1).Basis(0).MinWidth(0).Children(func() {
								dagFieldBox(c, p, "ns-in-"+ns.loadedID, "Inputs", &ns.inputsDraft, true, nil, nil)
							})
							ui.Column(c).Grow(1).Basis(0).MinWidth(0).Children(func() {
								dagFieldBox(c, p, "ns-out-"+ns.loadedID, "Outputs", &ns.outputsDraft, true, nil, nil)
							})
						})
						if outs := splitCommaTrimmed(ns.outputsDraft); len(outs) > 0 {
							ui.Row(c).FillWidth().Wrap().Gap(4).Children(func() {
								for _, op := range outs {
									nebulaStatusPill(c, op, resolveDAGKindVisual(ns.editing.Category, p).color)
								}
							})
						}
					})

					// Section 3: Runner & Sandbox Isolation
					s.nsFormCard(c, p, func() string {
						if zh {
							return "3. 执行器与沙盒挂载 (Runner & Sandbox)"
						}
						return "3. Runner & Sandbox"
					}(), func() {
						// Runner kind
						ui.Row(c).FillWidth().Wrap().Gap(4).AlignItems(ui.Center).Children(func() {
							lbl := "Kind:"
							if zh {
								lbl = "形态:"
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Width(42)
							for _, rk := range []string{"exec", "agent", "jev", "human"} {
								k := rk
								active := ns.editing.Runner.Kind == k
								btn := ui.ButtonBase(c.Key("ns-rkind-"+k)).Label(k).
									Height(23).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer)
								if active {
									btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
								} else {
									btn.Background(p.Surface).Border(1, p.BorderSubtle)
								}
								fg := p.TextMuted
								if active {
									fg = p.Accent
								}
								btn.Children(func() {
									ui.Text(c, k).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(fg).SingleLine()
								}).OnClick(func() { ns.editing.Runner.Kind = k })
							}
						})

						// Runtime
						ui.Row(c).FillWidth().Wrap().Gap(4).AlignItems(ui.Center).Children(func() {
							lbl := "Run:"
							if zh {
								lbl = "运行:"
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Width(42)
							for _, rt := range []string{"shell", "claude", "codex", "agy", "pi", "dim", "mude-1.0", "human"} {
								rID := rt
								active := ns.editing.Runner.Runtime == rID
								btn := ui.ButtonBase(c.Key("ns-rrt-"+rID)).Label(rID).
									Height(23).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer)
								if active {
									btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
								} else {
									btn.Background(p.Surface).Border(1, p.BorderSubtle)
								}
								fg := p.TextMuted
								if active {
									fg = p.Text
								}
								btn.Children(func() {
									ui.Text(c, dagRunnerDisplayShort(rID)).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
								}).OnClick(func() { ns.editing.Runner.Runtime = rID })
							}
						})

						// Sandbox Mode
						ui.Row(c).FillWidth().Wrap().Gap(4).AlignItems(ui.Center).Children(func() {
							lbl := "Mode:"
							if zh {
								lbl = "沙盒:"
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Width(42)
							for _, sm := range []string{"worktree", "container", "readonly", "host", "blackboard"} {
								m := sm
								active := ns.editing.Sandbox.Mode == m
								btn := ui.ButtonBase(c.Key("ns-sb-"+m)).Label(m).
									Height(23).Padding(0, 7.5).Radius(6).Center().Cursor(ui.CursorPointer)
								if active {
									btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
								} else {
									btn.Background(p.Surface).Border(1, p.BorderSubtle)
								}
								fg := p.TextMuted
								if active {
									fg = p.Accent
								}
								btn.Children(func() {
									ui.Text(c, m).Font(p.CodeFont).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
								}).OnClick(func() { ns.editing.Sandbox.Mode = m })
							}
						})

						dagFieldBox(c, p, "ns-cmd-"+ns.loadedID, func() string {
							if zh {
								return "启动命令 (exec 节点有效)"
							}
							return "Entrypoint Command"
						}(), &ns.cmdDraft, true, nil, nil)

						// Hardware passthrough switches
						ui.Row(c).FillWidth().Wrap().Gap(12).AlignItems(ui.Center).Children(func() {
							gpuLbl, audLbl := "GPU (/dev/dri)", "Dummy Audio"
							if zh {
								gpuLbl = "GPU 渲染直通"
								audLbl = "虚拟声卡"
							}
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								nebulaToggleSwitch(c, p, "ns-gpu-sw", gpuLbl, ns.editing.Sandbox.GPU, false, func(v bool) {
									ns.editing.Sandbox.GPU = v
								})
								ui.Text(c, gpuLbl).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
							})
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								nebulaToggleSwitch(c, p, "ns-audio-sw", audLbl, ns.editing.Sandbox.DummyAudio, false, func(v bool) {
									ns.editing.Sandbox.DummyAudio = v
								})
								ui.Text(c, audLbl).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
							})
						})

						// Dynamic Mount Rules
						ui.Column(c).FillWidth().Gap(5).Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
								mLbl := "Mounts (rw / ro / deny)"
								addM := "+ Mount"
								if zh {
									mLbl = "目录隔离挂载规则"
									addM = "+ 添加规则"
								}
								ui.Text(c, mLbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Grow(1)
								ab := ui.ButtonBase(c.Key("ns-add-mount")).Label(addM).Height(21).Padding(0, 7).Radius(5.5).Center().
									Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
								ab.Children(func() { ui.Text(c, addM).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine() }).
									OnClick(func() {
										ns.editing.Sandbox.Mounts = append(ns.editing.Sandbox.Mounts, app.DAGNodeMount{Path: "src", Access: "rw"})
									})
							})
							delMountIdx := -1
							for i := range ns.editing.Sandbox.Mounts {
								idx := i
								mnt := &ns.editing.Sandbox.Mounts[idx]
								ui.Row(c.Key(fmt.Sprintf("ns-mnt-%s-%d", ns.loadedID, idx))).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
									pBox := ui.Row(c).Grow(1).Basis(0).MinWidth(0).Height(27).Padding(0, 8).AlignItems(ui.Center)
									styleGlassField(pBox, p, false)
									pBox.Children(func() {
										glassTextInput(c.Key(fmt.Sprintf("ns-mnt-path-%s-%d", ns.loadedID, idx)), p, &mnt.Path).
											Placeholder("src / tests").PlaceholderColor(p.TextSubtle).
											Label("Mount path").Grow(1).MinWidth(0).Font(p.CodeFont).FontSize(11).TextColor(p.Text).FocusRing(false)
									})
									for _, acc := range []string{"rw", "ro", "deny"} {
										a := acc
										sel := mnt.Access == a
										col := p.Accent
										if a == "deny" {
											col = p.Danger
										} else if a == "ro" {
											col = p.Info
										}
										ab := ui.ButtonBase(c.Key(fmt.Sprintf("ns-mnt-acc-%d-%s", idx, a))).Label(a).
											Height(25).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer)
										if sel {
											ab.Background(col.Alpha(0.16)).Border(1, col.Alpha(0.5))
										} else {
											ab.Background(p.Surface).Border(1, p.BorderSubtle)
										}
										fg := p.TextSubtle
										if sel {
											fg = col
										}
										ab.Children(func() {
											ui.Text(c, a).Font(p.CodeFont).FontSize(10.5).FontWeight(620).TextColor(fg).SingleLine()
										}).OnClick(func() { mnt.Access = a })
									}
									db := ui.ButtonBase(c.Key(fmt.Sprintf("ns-mnt-del-%d", idx))).Label("Remove").Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer)
									if db.Hovered() {
										db.Background(p.DangerSurface)
									}
									db.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.Danger) }).
										OnClick(func() { delMountIdx = idx })
								})
							}
							if delMountIdx >= 0 {
								ns.editing.Sandbox.Mounts = append(ns.editing.Sandbox.Mounts[:delMountIdx], ns.editing.Sandbox.Mounts[delMountIdx+1:]...)
							}
						})
					})

					// Section 4: Properties Schema Designer
					s.nsFormCard(c, p, func() string {
						if zh {
							return "4. 节点配置表单设计器 (Properties)"
						}
						return "4. Properties Form Schema"
					}(), func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
							hint := "Exposed in Template Inspector via KEPHAL_NODE_PROPS_JSON"
							addP := "+ Add Property"
							if zh {
								hint = "选中节点时自动渲染为配置表单并注入 KEPHAL_NODE_PROPS_JSON"
								addP = "+ 添加参数"
							}
							ui.Text(c, hint).FontSize(10.5).TextColor(p.TextSubtle).Grow(1).SingleLine().Ellipsis("…")
							ab := ui.ButtonBase(c.Key("ns-add-prop")).Label(addP).Height(22).Padding(0, 8).Radius(6).Center().
								Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
							ab.Children(func() { ui.Text(c, addP).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine() }).
								OnClick(func() {
									ns.editing.Properties = append(ns.editing.Properties, app.DAGNodeProperty{
										Name:    fmt.Sprintf("param_%d", len(ns.editing.Properties)+1),
										Label:   "参数标题",
										Type:    "string",
										Default: "",
									})
								})
						})

						delPropIdx := -1
						for i := range ns.editing.Properties {
							idx := i
							pr := &ns.editing.Properties[idx]
							ui.Row(c.Key(fmt.Sprintf("ns-prop-%s-%d", ns.loadedID, idx))).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
								miniInput := func(subKey, ph string, val *string, mono bool) {
									b := ui.Row(c).Grow(1).Basis(0).MinWidth(0).Height(27).Padding(0, 7).AlignItems(ui.Center)
									styleGlassField(b, p, false)
									b.Children(func() {
										in := glassTextInput(c.Key(subKey), p, val).Placeholder(ph).PlaceholderColor(p.TextSubtle).
											Label(ph).Grow(1).MinWidth(0).FontSize(11).TextColor(p.Text).FocusRing(false)
										if mono {
											in.Font(p.CodeFont)
										}
									})
								}
								miniInput(fmt.Sprintf("ns-pk-%s-%d", ns.loadedID, idx), "name", &pr.Name, true)
								miniInput(fmt.Sprintf("ns-pl-%s-%d", ns.loadedID, idx), "label", &pr.Label, false)
								// Cycle type pill (string -> number -> boolean -> file)
								curType := pr.Type
								if curType == "" {
									curType = "string"
								}
								tb := ui.ButtonBase(c.Key(fmt.Sprintf("ns-pt-%d", idx))).Label(curType).
									Height(26).Width(58).Radius(6).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35)).Cursor(ui.CursorPointer)
								tb.Children(func() {
									ui.Text(c, curType).Font(p.CodeFont).FontSize(10).FontWeight(600).TextColor(p.Accent).SingleLine()
								}).OnClick(func() {
									switch pr.Type {
									case "string", "":
										pr.Type = "number"
									case "number":
										pr.Type = "boolean"
									case "boolean":
										pr.Type = "file"
									default:
										pr.Type = "string"
									}
								})
								miniInput(fmt.Sprintf("ns-pd-%s-%d", ns.loadedID, idx), "default", &pr.Default, true)
								db := ui.ButtonBase(c.Key(fmt.Sprintf("ns-pdel-%d", idx))).Label("Remove").Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer)
								if db.Hovered() {
									db.Background(p.DangerSurface)
								}
								db.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.Danger) }).
									OnClick(func() { delPropIdx = idx })
							})
						}
						if delPropIdx >= 0 {
							ns.editing.Properties = append(ns.editing.Properties[:delPropIdx], ns.editing.Properties[delPropIdx+1:]...)
						}
					})
				})
			})
		}

		renderCodeActions := func(compact bool) {
			testLbl, saveLbl := "Test", "Save"
			if zh {
				testLbl = "试跑"
				saveLbl = "保存节点"
			}
			if !compact || stageW >= 640 {
				s.ghLiquidPillBtn(c, p, "ns-test-btn", testLbl, kubai.Zap(), false, false, false).
					OnClick(s.testCurrentNodePlugin)
			} else {
				s.ghGhostIconBtn(c, p, "ns-test-btn", testLbl, kubai.Zap(), false, false).
					OnClick(s.testCurrentNodePlugin)
			}

			lobeBtn(c, p, "ns-save-btn", saveLbl, btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Save(),
				Loading: ns.saving,
			}).OnClick(s.saveCurrentNodePlugin)

			delBtn := ui.ButtonBase(c.Key("ns-del-btn")).Label("Delete").Size(26, 26).Radius(7).Center().Shrink(0).
				Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.3)).Cursor(ui.CursorPointer).Transition(pr3Tr)
			if delBtn.Hovered() {
				delBtn.Background(p.Danger.Alpha(0.24))
			}
			if !reduceMotion && delBtn.Pressed() {
				delBtn.Scale(0.94, 0.94)
			}
			delBtn.Children(func() { ui.Icon(c, kubai.Trash2()).FontSize(12).TextColor(p.Danger) }).
				OnClick(s.deleteCurrentNodePlugin)
		}

		renderCodeModeToggle := func() {
			scLbl, jsLbl := "Script", "node.json"
			if zh {
				scLbl = "脚本 / Prompt"
			}
			const (
				segH   float32 = 22
				segGap float32 = 2
				padX   float32 = 2
			)
			segW := float32(92)
			if !zh {
				segW = 76
			}
			targetPos := float32(0)
			if ns.jsonMode {
				targetPos = 1
			}
			bg, border := glassChoiceTrackColors(p)
			modeBox := ui.Row(c.Key("ns-code-mode-track")).Role(ui.RoleTabList).FocusGroup(ui.Horizontal).
				Height(segH+4).Padding(2, padX).Gap(segGap).Radius(radiusPill).AlignItems(ui.Center).Shrink(0).
				Background(bg).Border(1, border)
			var thumbPos float32
			if reduceMotion || bypassAnim {
				thumbPos = modeBox.Jump("ns-code-mode-pos", targetPos)
			} else {
				thumbPos = clampF32(modeBox.AnimateTo("ns-code-mode-pos", targetPos, ui.Animation{
					Duration: pr3MotionDur,
					Ease:     motion.SoftEase,
				}), 0, 1)
			}
			modeBox.Draw(func(pt *ui.Painter, r ui.Rect) {
				mid := 4 * thumbPos * (1 - thumbPos)
				stretchW := segW * 0.12 * mid
				h := segH - segH*0.05*mid
				x := r.X + padX + thumbPos*(segW+segGap) - stretchW*0.5
				y := r.Y + (r.H-h)*0.5
				paintLiquidActivePill(pt, ui.Rect{X: x, Y: y, W: segW + stretchW, H: h}, h*0.5, p, 1)
			})
			modeBox.Children(func() {
				sb := ui.ButtonBase(c.Key("ns-tab-script")).Role(ui.RoleTab).Label(scLbl).AccessSelected(!ns.jsonMode).
					Width(segW).Height(segH).Radius(radiusPill).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
				sbFg := p.TextMuted
				sbFw := 520
				if !ns.jsonMode {
					sbFg = p.Text
					sbFw = 600
				} else if sb.Hovered() {
					sb.Background(settingsGlassHoverBg(p))
					sbFg = p.Text
				}
				if !reduceMotion && sb.Pressed() {
					sb.Scale(0.95, 0.95)
				}
				sb.Children(func() { ui.Text(c, scLbl).FontSize(11).FontWeight(sbFw).TextColor(sbFg).SingleLine() }).
					OnClick(func() {
						if !ns.jsonMode {
							return
						}
						if err := s.collectNodeStudioFormIntoEditing(); err != nil {
							ns.msg = "JSON: " + err.Error()
							ns.msgErr = true
							return
						}
						ns.jsonMode = false
						s.resetNodeStudioCodeEditor(ns.editing.ScriptBody, ns.editing.ScriptName)
					})

				jb := ui.ButtonBase(c.Key("ns-tab-json")).Role(ui.RoleTab).Label(jsLbl).AccessSelected(ns.jsonMode).
					Width(segW).Height(segH).Radius(radiusPill).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
				jbFg := p.TextMuted
				jbFw := 520
				if ns.jsonMode {
					jbFg = p.Text
					jbFw = 600
				} else if jb.Hovered() {
					jb.Background(settingsGlassHoverBg(p))
					jbFg = p.Text
				}
				if !reduceMotion && jb.Pressed() {
					jb.Scale(0.95, 0.95)
				}
				jb.Children(func() { ui.Text(c, jsLbl).Font(p.CodeFont).FontSize(11).FontWeight(jbFw).TextColor(jbFg).SingleLine() }).
					OnClick(func() {
						if ns.jsonMode {
							return
						}
						_ = s.collectNodeStudioFormIntoEditing()
						ns.jsonMode = true
						raw, _ := json.MarshalIndent(ns.editing, "", "  ")
						s.resetNodeStudioCodeEditor(string(raw)+"\n", "node.json")
					})
			})
		}

		renderCodePaneBody := func(showTopActions bool) {
			codeModeKey, codeModeOrder := "script", 0
			if ns.jsonMode {
				codeModeKey, codeModeOrder = "json", 1
			}
			codeProg, codeDir, _ := ns.codeModeAnim.eval(c, codeModeKey, codeModeOrder, pr3MotionDur, reduceMotion, bypassAnim)

			ui.Row(c).FillWidth().Height(42).Padding(0, 12).Gap(6).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface.Alpha(0.55)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				renderCodeModeToggle()
				ui.Spacer(c)
				if showTopActions {
					renderCodeActions(false)
				}
			})

			// Sleek IDE Breadcrumb & Filename Bar (clamped cleanly for narrow screens)
			ui.Row(c).FillWidth().Height(30).Padding(0, 12).Gap(6).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface.Alpha(0.32)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Icon(c, kubai.FileText()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
				dirPrefix := "nodes/" + ns.editing.ID + "/"
				ui.Text(c, dirPrefix).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
				if ns.jsonMode {
					ui.Text(c, "node.json").Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
				} else {
					fBox := ui.Row(c).Width(132).Shrink(1).MinWidth(68).Height(22).Padding(0, 7).AlignItems(ui.Center)
					styleGlassField(fBox, p, false)
					fBox.Children(func() {
						in := glassTextInput(c.Key("ns-script-name-"+ns.loadedID), p, &ns.editing.ScriptName).
							Placeholder("entrypoint.sh").PlaceholderColor(p.TextSubtle).
							Label("Script filename").Grow(1).MinWidth(0).Font(p.CodeFont).FontSize(11).TextColor(p.Text).FocusRing(false)
						if in.Changed() && ns.codeEditor != nil && ns.codeEditor.Buffer != nil {
							if lang := editor.LanguageFor(ns.editing.ScriptName); lang != nil {
								ns.codeEditor.Buffer.SetLanguage(lang)
							}
						}
					})
				}
				ui.Spacer(c)
				if ns.msg != "" {
					col := p.Success
					if ns.msgErr {
						col = p.Danger
					}
					ui.Text(c, ns.msg).Font(p.CodeFont).FontSize(10.5).TextColor(col).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
				}
			})

			if ns.codeEditor == nil {
				s.resetNodeStudioCodeEditor(ns.editing.ScriptBody, ns.editing.ScriptName)
			}
			ns.codeEditor.Font.Family = p.CodeFont
			edTheme := p.editorTheme(c.Theme())
			edTheme.Background = p.CodeBg
			edTheme.ActiveLine = p.Accent.Alpha(0.06)
			ns.codeEditor.Theme = edTheme
			edWrap := ui.Column(c.Key("ns-code-editor-wrap")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Clip()
			if codeProg < 0.999 {
				applyDirectionalReveal(edWrap, codeProg, codeDir, true, 12, 0)
			}
			edWrap.Children(func() {
				editor.View(c.Key("ns-code-editor-"+ns.loadedID), ns.codeEditor).Grow(1).FillWidth().MinHeight(0)
			})
		}

		if stageW >= 920 {
			// ── Wide Desktop (3-Pane Side-by-Side IDE) ──
			ui.Column(c.Key("ns-form-pane")).Grow(1).Basis(0).MinWidth(0).FillHeight().MinHeight(0).Clip().
				BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().Height(42).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
					Background(p.Surface.Alpha(0.45)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					hdr := "Declarative Schema & Sandbox"
					if zh {
						hdr = "节点声明、沙盒与参数表单设计器"
					}
					ui.Icon(c, kubai.Sliders()).FontSize(13).TextColor(p.Accent).Shrink(0)
					ui.Text(c, hdr).FontSize(12.5).FontWeight(630).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				})
				renderFormScroll()
			})

			ui.Column(c.Key("ns-code-pane")).Grow(1).Basis(0).MinWidth(0).FillHeight().MinHeight(0).Clip().Children(func() {
				renderCodePaneBody(true)
			})
			return
		}

		// ── Compact / Low-Resolution Mode (2-Pane Tabbed Workspace) ──
		cProg, cDir, _ := ns.compactTabAnim.eval(
			c,
			fmt.Sprintf("ns-compact:%d", ns.compactTab),
			ns.compactTab,
			pr3MotionDur,
			reduceMotion,
			bypassAnim,
		)
		ui.Column(c.Key("ns-compact-workspace")).Grow(1).Basis(0).MinWidth(0).FillHeight().MinHeight(0).Clip().Children(func() {
			ui.Row(c.Key("ns-compact-header")).FillWidth().Height(42).Padding(0, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface.Alpha(0.55)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				const (
					segH   float32 = 24
					segGap float32 = 2
					padX   float32 = 2.5
				)
				segW := float32(74)
				if !zh {
					segW = 70
				}
				targetPos := float32(0)
				if ns.compactTab == 1 {
					targetPos = 1
				}
				bg, border := glassChoiceTrackColors(p)
				track := ui.Row(c.Key("ns-compact-tabs")).Role(ui.RoleTabList).FocusGroup(ui.Horizontal).
					Height(segH+5).Padding(2.5, padX).Gap(segGap).Radius(radiusPill).AlignItems(ui.Center).Shrink(0).
					Background(bg).Border(1, border)
				var thumbPos float32
				if reduceMotion || bypassAnim {
					thumbPos = track.Jump("ns-compact-pos", targetPos)
				} else {
					thumbPos = clampF32(track.AnimateTo("ns-compact-pos", targetPos, ui.Animation{
						Duration: pr3MotionDur,
						Ease:     motion.SoftEase,
					}), 0, 1)
				}
				track.Draw(func(pt *ui.Painter, r ui.Rect) {
					mid := 4 * thumbPos * (1 - thumbPos)
					stretchW := segW * 0.12 * mid
					h := segH - segH*0.05*mid
					x := r.X + padX + thumbPos*(segW+segGap) - stretchW*0.5
					y := r.Y + (r.H-h)*0.5
					paintLiquidActivePill(pt, ui.Rect{X: x, Y: y, W: segW + stretchW, H: h}, h*0.5, p, 1)
				})
				track.Children(func() {
					tabs := []struct {
						idx   int
						key   string
						label string
					}{
						{0, "form", "Schema"},
						{1, "code", "Code"},
					}
					if zh {
						tabs[0].label = "参数配置"
						tabs[1].label = "脚本源码"
					}
					for _, tb := range tabs {
						opt := tb
						active := ns.compactTab == opt.idx
						btn := ui.ButtonBase(c.Key("ns-compact-tab-"+opt.key)).Role(ui.RoleTab).Label(opt.label).AccessSelected(active).
							Width(segW).Height(segH).Radius(radiusPill).Center().Cursor(ui.CursorPointer).Transition(pr3Tr)
						fg := p.TextMuted
						fw := 520
						if active {
							fg = p.Text
							fw = 600
						} else if btn.Hovered() {
							btn.Background(settingsGlassHoverBg(p))
							fg = p.Text
						}
						if !reduceMotion && btn.Pressed() {
							btn.Scale(0.95, 0.95)
						}
						btn.Children(func() {
							ui.Text(c, opt.label).FontSize(11).FontWeight(fw).TextColor(fg).SingleLine()
						}).OnClick(func() {
							ns.compactTab = opt.idx
						})
					}
				})

				ui.Spacer(c)
				renderCodeActions(true)
			})

			cBody := ui.Column(c.Key("ns-compact-body")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Clip()
			if cProg < 0.999 {
				applyDirectionalReveal(cBody, cProg, cDir, true, 16, 0)
			}
			cBody.Children(func() {
				if ns.compactTab == 1 {
					renderCodePaneBody(false)
					return
				}
				renderFormScroll()
			})
		})
	})
}

func (s *desktop) nsFormCard(c *ui.Context, p palette, title string, body func()) {
	ui.Column(c).FillWidth().Padding(12, 14).Gap(9).Radius(11).
		Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
		ui.Text(c, title).FontSize(12).FontWeight(640).TextColor(p.Text)
		body()
	})
}
