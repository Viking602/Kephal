package ui

import (
	"fmt"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

type changeTreeNode struct {
	Key      string
	Name     string
	IsDir    bool
	Status   string
	Added    int
	Removed  int
	Binary   bool
	Children []*changeTreeNode
}

// buildChangeTree builds a sorted, path-compressed directory/file tree for a
// turn's changed files summary card (e.g. collapsing single-child directory
// chains like internal -> ui into "internal/ui", while keeping branching dirs
// like "internal" collapsed at the top level).
func buildChangeTree(files []domain.ChangedFile) []*changeTreeNode {
	root := &changeTreeNode{IsDir: true}
	for _, f := range files {
		clean := normalizeChangedDisplayPath(f.Path, "")
		if clean == "" {
			continue
		}
		parts := strings.Split(clean, "/")
		cur := root
		acc := ""
		for i, part := range parts {
			if part == "" {
				continue
			}
			if acc == "" {
				acc = part
			} else {
				acc += "/" + part
			}
			isLast := i == len(parts)-1
			if isLast {
				cur.Children = append(cur.Children, &changeTreeNode{
					Key:     clean,
					Name:    part,
					IsDir:   false,
					Status:  f.Status,
					Added:   f.Added,
					Removed: f.Removed,
					Binary:  f.Binary,
				})
				break
			}
			var next *changeTreeNode
			for _, ch := range cur.Children {
				if ch.IsDir && ch.Name == part {
					next = ch
					break
				}
			}
			if next == nil {
				next = &changeTreeNode{
					Key:   acc,
					Name:  part,
					IsDir: true,
				}
				cur.Children = append(cur.Children, next)
			}
			next.Added += f.Added
			next.Removed += f.Removed
			cur = next
		}
	}
	finalizeChangeTree(root.Children)
	return root.Children
}

func finalizeChangeTree(nodes []*changeTreeNode) {
	for _, n := range nodes {
		if !n.IsDir {
			continue
		}
		for len(n.Children) == 1 && n.Children[0].IsDir {
			only := n.Children[0]
			n.Name = n.Name + "/" + only.Name
			n.Key = only.Key
			n.Children = only.Children
		}
		finalizeChangeTree(n.Children)
	}
	slices.SortFunc(nodes, func(a, b *changeTreeNode) int {
		if a.IsDir != b.IsDir {
			if a.IsDir {
				return -1
			}
			return 1
		}
		if c := strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name)); c != 0 {
			return c
		}
		return strings.Compare(a.Name, b.Name)
	})
}

func collectChangeTreeDirKeys(rowKey string, nodes []*changeTreeNode, out *[]string) {
	for _, n := range nodes {
		if !n.IsDir {
			continue
		}
		*out = append(*out, rowKey+"/dir/"+n.Key)
		collectChangeTreeDirKeys(rowKey, n.Children, out)
	}
}

func normalizeChangedDisplayPath(rawPath, worktree string) string {
	p := strings.TrimSpace(rawPath)
	if p == "" {
		return ""
	}
	p = strings.ReplaceAll(p, `\`, `/`)
	if wt := strings.TrimSpace(worktree); wt != "" {
		wtSlash := strings.TrimRight(strings.ReplaceAll(filepath.Clean(wt), `\`, `/`), "/")
		if wtSlash != "" {
			prefix := wtSlash + "/"
			if runtime.GOOS == "windows" {
				if len(p) > len(prefix) && strings.EqualFold(p[:len(prefix)], prefix) {
					p = p[len(prefix):]
				}
			} else if strings.HasPrefix(p, prefix) {
				p = p[len(prefix):]
			}
		}
	}
	p = strings.TrimPrefix(p, "./")
	p = strings.TrimLeft(p, "/")
	if p == "." {
		return ""
	}
	return p
}

func isEditToolTitle(title string) bool {
	if title == "File changes" {
		return true
	}
	if strings.HasPrefix(title, "Shell · ") {
		return false
	}
	lowerTitle := strings.ToLower(strings.TrimSpace(title))
	return lowerTitle == "edit" || lowerTitle == "write" || lowerTitle == "multiedit" ||
		lowerTitle == "multi_edit" || lowerTitle == "notebookedit" || lowerTitle == "notebook_edit" ||
		lowerTitle == "edit_file" || lowerTitle == "write_file" || lowerTitle == "write_to_file" ||
		lowerTitle == "create_file" || lowerTitle == "delete_file" || lowerTitle == "remove_file" ||
		lowerTitle == "move_file" || lowerTitle == "rename_file" || lowerTitle == "apply_patch" ||
		lowerTitle == "replace_file_content" || lowerTitle == "multi_replace_file_content" ||
		lowerTitle == "str_replace_editor" || lowerTitle == "str_replace_based_edit_tool"
}

func isFailedEditToolStatus(status string) bool {
	low := strings.ToLower(strings.TrimSpace(status))
	if low == "" {
		return false
	}
	return strings.HasPrefix(low, "failed") ||
		strings.HasPrefix(low, "error") ||
		strings.HasPrefix(low, "cancelled") ||
		strings.HasPrefix(low, "canceled") ||
		strings.HasPrefix(low, "declined") ||
		strings.HasPrefix(low, "denied") ||
		strings.HasPrefix(low, "rejected") ||
		strings.HasPrefix(low, "interrupted")
}

func isAbsolutePath(rawPath string) bool {
	p := strings.TrimSpace(strings.ReplaceAll(rawPath, `\`, `/`))
	if strings.HasPrefix(p, "/") {
		return true
	}
	return len(p) >= 3 && ((p[0] >= 'a' && p[0] <= 'z') || (p[0] >= 'A' && p[0] <= 'Z')) && p[1] == ':' && p[2] == '/'
}

func normalizeWorktreeChangedPath(rawPath, worktree string) string {
	p := strings.TrimSpace(rawPath)
	if p == "" {
		return ""
	}
	if wt := strings.TrimSpace(worktree); wt != "" && isAbsolutePath(p) {
		pSlash := strings.ReplaceAll(p, `\`, `/`)
		wtSlash := strings.TrimRight(strings.ReplaceAll(filepath.Clean(wt), `\`, `/`), "/")
		if wtSlash == "" {
			return ""
		}
		prefix := wtSlash + "/"
		caseInsensitive := runtime.GOOS == "windows" || (len(wtSlash) >= 2 && wtSlash[1] == ':')
		if caseInsensitive {
			if len(pSlash) <= len(prefix) || !strings.EqualFold(pSlash[:len(prefix)], prefix) {
				return ""
			}
			p = pSlash[len(prefix):]
		} else {
			if !strings.HasPrefix(pSlash, prefix) {
				return ""
			}
			p = pSlash[len(prefix):]
		}
	}
	norm := normalizeChangedDisplayPath(p, "")
	if norm == "" || norm == ".." || strings.HasPrefix(norm, "../") {
		return ""
	}
	return norm
}

// extractTurnChangesFromTools synthesizes a TurnChanges summary from parsed edit
// tool calls when a completed run has no persisted Git "changes" entry (for
// plain non-Git folders or older pre-feature runs in history).
func (s *desktop) extractTurnChangesFromTools(rows []timelineRow, worktree string) *domain.TurnChanges {
	var files []domain.ChangedFile
	indexByKey := make(map[string]int)

	addFile := func(rawPath, status string, added, removed int) {
		norm := normalizeWorktreeChangedPath(rawPath, worktree)
		if norm == "" {
			return
		}
		key := norm
		if runtime.GOOS == "windows" {
			key = strings.ToLower(norm)
		}
		if idx, ok := indexByKey[key]; ok {
			files[idx].Added += added
			files[idx].Removed += removed
			if files[idx].Status == "" && status != "" {
				files[idx].Status = status
			}
			return
		}
		indexByKey[key] = len(files)
		files = append(files, domain.ChangedFile{
			Path:    norm,
			Status:  status,
			Added:   added,
			Removed: removed,
		})
	}

	var scan func(list []timelineRow)
	scan = func(list []timelineRow) {
		for _, r := range list {
			if len(r.folded) > 0 {
				scan(r.folded)
			}
			if r.kind != timelineRowToolGroup && r.kind != timelineRowToolStep {
				continue
			}
			for _, tool := range r.tools {
				if !isEditToolTitle(tool.Title) || isFailedEditToolStatus(tool.Status) {
					continue
				}
				stats := s.cachedEditStatsFor(tool, tool.Title == "File changes")
				lowerTitle := strings.ToLower(strings.TrimSpace(tool.Title))
				isWrite := lowerTitle == "write" || lowerTitle == "write_file" || lowerTitle == "write_to_file" || lowerTitle == "create_file"
				isDelete := lowerTitle == "delete_file" || lowerTitle == "remove_file"
				for _, f := range stats.files {
					st := "M"
					if isDelete {
						st = "D"
					} else if isWrite && f.Removed == 0 {
						st = "A"
					}
					addFile(f.Path, st, f.Added, f.Removed)
				}
			}
		}
	}
	scan(rows)

	if len(files) == 0 {
		return nil
	}
	slices.SortFunc(files, func(a, b domain.ChangedFile) int {
		if c := strings.Compare(strings.ToLower(a.Path), strings.ToLower(b.Path)); c != 0 {
			return c
		}
		return strings.Compare(a.Path, b.Path)
	})
	var totalAdd, totalRem int
	for _, f := range files {
		totalAdd += f.Added
		totalRem += f.Removed
	}
	return &domain.TurnChanges{
		Files:   files,
		Added:   totalAdd,
		Removed: totalRem,
	}
}

func (s *desktop) openTurnChangesDiff(t domain.Thread, tc domain.TurnChanges, filePath string) {
	s.setShowWorkspace(true)
	pv := s.panel(t.ID)
	if t.HasGitBaseline() {
		s.setPage(wsPageChanges)
		if filePath == "" && len(tc.Files) == 1 {
			filePath = tc.Files[0].Path
		}
		if filePath != "" {
			pv.changesDirty = true
			s.openDiff(t.ID, filePath)
			return
		}
		pv.selectDiff("")
		s.loadChangesFor(t.ID, true)
		return
	}
	// Plain folder fallback: open the target file in Workspace -> Files tab.
	s.setPage(0)
	target := filePath
	if target == "" && len(tc.Files) > 0 {
		target = tc.Files[0].Path
	}
	if target != "" {
		s.openFile(t.ID, target)
	} else {
		s.loadFiles(t.ID, pv.dir)
	}
}

func (s *desktop) turnChangesTitle(count int) string {
	if s.isZH() {
		return fmt.Sprintf("%d 个已更改的文件", count)
	}
	if count == 1 {
		return "1 changed file"
	}
	return fmt.Sprintf("%d changed files", count)
}

func renderDiffDeltaPair[P paletteValue](pal P, added, removed int, fontSize float32, fontWeight int) {
	if added <= 0 && removed <= 0 {
		return
	}
	pillStyleFn := func() bool {
		return readPalette(pal).Nebula && fontSize >= 12
	}
	ui.Row().Style(style.Align(style.Center), style.Gap(6), style.NoShrink(true)).Children(func() {
		if added > 0 {
			ui.Show(pillStyleFn, func() {
				ui.Row().Style(
					style.Height(20),
					style.Padding(0, 6.5),
					style.Radius(10),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := readPalette(pal)
						addBg := p.Success.Alpha(0.11)
						addBd := p.Success.Alpha(0.24)
						if p.Dark {
							addBg = p.Success.Alpha(0.15)
							addBd = p.Success.Alpha(0.28)
						}
						return style.Of(style.Background(addBg), style.BorderColor(addBd))
					}),
				).Children(func() {
					ui.Textf("+%d", added).Style(
						style.Font(func() string { return readPalette(pal).CodeFont }),
						style.FontFeatures("tnum"),
						style.FontSize(fontSize-1),
						style.FontWeight(style.Weight(fontWeight)),
						style.TextColor(func() style.Color { return readPalette(pal).Success }),
						style.SingleLine(true),
					)
				})
			}, func() {
				ui.Textf("+%d", added).Style(
					style.Font(func() string { return readPalette(pal).CodeFont }),
					style.FontFeatures("tnum"),
					style.FontSize(fontSize),
					style.FontWeight(style.Weight(fontWeight)),
					style.TextColor(func() style.Color { return readPalette(pal).Success }),
					style.SingleLine(true),
				)
			})
		}
		if removed > 0 {
			ui.Show(pillStyleFn, func() {
				ui.Row().Style(
					style.Height(20),
					style.Padding(0, 6.5),
					style.Radius(10),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := readPalette(pal)
						delBg := p.Danger.Alpha(0.11)
						delBd := p.Danger.Alpha(0.24)
						if p.Dark {
							delBg = p.Danger.Alpha(0.15)
							delBd = p.Danger.Alpha(0.28)
						}
						return style.Of(style.Background(delBg), style.BorderColor(delBd))
					}),
				).Children(func() {
					ui.Textf("-%d", removed).Style(
						style.Font(func() string { return readPalette(pal).CodeFont }),
						style.FontFeatures("tnum"),
						style.FontSize(fontSize-1),
						style.FontWeight(style.Weight(fontWeight)),
						style.TextColor(func() style.Color { return readPalette(pal).Danger }),
						style.SingleLine(true),
					)
				})
			}, func() {
				ui.Textf("-%d", removed).Style(
					style.Font(func() string { return readPalette(pal).CodeFont }),
					style.FontFeatures("tnum"),
					style.FontSize(fontSize),
					style.FontWeight(style.Weight(fontWeight)),
					style.TextColor(func() style.Color { return readPalette(pal).Danger }),
					style.SingleLine(true),
				)
			})
		}
	})
}

func (s *desktop) turnChangesCard(_ palette, t domain.Thread, v *sessionView, row timelineRow) {
	if row.turnChanges == nil || len(row.turnChanges.Files) == 0 {
		return
	}
	tc := *row.turnChanges
	tree := row.changeTree
	if len(tree) == 0 {
		tree = buildChangeTree(tc.Files)
	}
	var dirKeys []string
	collectChangeTreeDirKeys(row.key, tree, &dirKeys)
	hasDirs := len(dirKeys) > 0
	allExpandedFn := func() bool {
		if !hasDirs {
			return false
		}
		for _, k := range dirKeys {
			if !v.isExpanded(k) {
				return false
			}
		}
		return true
	}

	renderCard := func() {
		card := ui.Column().Key(row.key).Style(
			style.Width(style.Fill),
			style.Margin(2, 0, 2, 0),
			style.Padding(7, 10, 7, 10),
			style.Gap(4),
			style.Radius(radiusCard),
			style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				cardBg := p.Surface.Alpha(0.42)
				cardBd := p.BorderSubtle
				if p.Nebula {
					if p.Dark {
						cardBg = style.RGBA(255, 255, 255, 0.048)
						cardBd = style.RGBA(255, 255, 255, 0.11)
					} else {
						cardBg = style.RGBA(255, 255, 255, 0.42)
						cardBd = style.RGBA(255, 255, 255, 0.72)
					}
				} else if !p.Dark {
					cardBg = p.PanelOpaque.Alpha(0.54)
				}
				return style.Of(style.Background(cardBg), style.BorderColor(cardBd))
			}),
		)

		card.Children(func() {
			// Header row: "17 个已更改的文件  +425  -241              ↕  [diff] 打开差异"
			ui.Row().Style(style.Width(style.Fill), style.MinHeight(24), style.Align(style.Center), style.Gap(8)).Children(func() {
				fileCount := len(tc.Files) + tc.TruncatedCount
				ui.Text(func() string {
					_ = s.rxInit().language.Get()
					return s.turnChangesTitle(fileCount)
				}).Style(
					style.FontSize(12.5),
					style.FontWeight(580),
					style.FontFeatures("tnum"),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
				)
				renderDiffDeltaPair(s.pal, tc.Added, tc.Removed, 12, 580)

				ui.Spacer()

				if hasDirs {
					toggleTipFn := func() string {
						_ = s.rxInit().language.Get()
						if allExpandedFn() {
							return s.tr("Collapse all")
						}
						return s.tr("Expand all")
					}
					toggleHov := ui.NewSignal(false)
					toggleBtn := ui.ButtonBase().Key(row.key+"/toggle-all").Label(toggleTipFn).
						Style(
							style.Width(26),
							style.Height(24),
							style.Radius(6),
							style.Align(style.Center),
							style.Justify(style.Center),
							style.NoShrink(true),
							style.Cursor(style.CursorPointer),
						).
						OnHover(toggleHov.Set)
					styleFileListAction(toggleBtn, s.pal)
					toggleBtn.Children(func() {
						ui.Icon(func() *ui.SVG {
							if allExpandedFn() {
								return kubai.ChevronsDownUp()
							}
							return kubai.ChevronsUpDown()
						}).Style(
							style.Width(13.5),
							style.Height(13.5),
							style.FontSize(13.5),
							style.TextColor(func() style.Color {
								p := s.pal()
								if toggleHov.Get() {
									return p.Text
								}
								return p.IconMuted
							}),
						)
					}).OnClick(func() {
						next := !allExpandedFn()
						for _, k := range dirKeys {
							v.setExpanded(k, next)
						}
					})
					overlay.Tooltip(toggleBtn, toggleTipFn, overlay.TooltipProps{})
				}

				diffHov := ui.NewSignal(false)
				diffBtn := ui.ButtonBase().Key(row.key+"/open-diff").Label(s.trSig("Open diff")).
					Style(
						style.Height(24),
						style.Padding(0, 7),
						style.Gap(5),
						style.Radius(6),
						style.Align(style.Center),
						style.NoShrink(true),
						style.Cursor(style.CursorPointer),
					).
					OnHover(diffHov.Set)
				styleFileListAction(diffBtn, s.pal)
				diffBtn.Children(func() {
					diffFg := func() style.Color {
						p := s.pal()
						if diffHov.Get() {
							return p.Text
						}
						return p.TextMuted
					}
					ui.Icon(kubai.FileDiff()).Style(style.Width(13), style.Height(13), style.FontSize(13), style.TextColor(diffFg), style.NoShrink(true))
					ui.Text(s.trSig("Open diff")).Style(style.FontSize(12), style.FontWeight(520), style.TextColor(diffFg), style.SingleLine(true))
				}).OnClick(func() {
					s.openTurnChangesDiff(t, tc, "")
				})
			})

			// Clean collapsible folder/file tree without vertical left rail line
			ui.Column().Key(row.key+"/tree").Style(style.Width(style.Fill), style.Padding(2, 0, 0, 0), style.Gap(1)).Children(func() {
				var renderNodes func(nodes []*changeTreeNode, depth int)
				renderNodes = func(nodes []*changeTreeNode, depth int) {
					for _, node := range nodes {
						n := node
						if n.IsDir {
							dirKey := row.key + "/dir/" + n.Key
							openFn := func() bool { return v.isExpanded(dirKey) }
							leftPad := float32(6 + depth*16)
							dirBtn := ui.ButtonBase().Key(dirKey).Label(n.Name).Expanded(openFn).
								Style(
									style.Width(style.Fill),
									style.Height(30),
									style.Padding(0, 8, 0, leftPad),
									style.Gap(7),
									style.Radius(6),
									style.Justify(style.Start),
									style.Align(style.Center),
									style.Cursor(style.CursorPointer),
								)
							styleFileListAction(dirBtn, s.pal)
							rotAnim := ui.NewAnimated(boolToF32(v.expanded[dirKey])*90, ui.Animation{Duration: 140 * time.Millisecond, Ease: ui.EaseOut})
							ui.Watch(openFn, func(open, _ bool) {
								target := float32(0)
								if open {
									target = 90
								}
								if s.reduceMotionPeek() {
									rotAnim.Jump(target)
								} else {
									rotAnim.Set(target)
								}
							})
							dirBtn.Children(func() {
								ui.Icon(kubai.ChevronRight()).Style(
									style.Width(12),
									style.Height(12),
									style.FontSize(12),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
									style.NoShrink(true),
									ui.LivePose(ui.AnimatedPose{Rotate: rotAnim}),
								)
								ui.Icon(func() *ui.SVG {
									if openFn() {
										return kubai.FolderOpen()
									}
									return kubai.Folder()
								}).Style(
									style.Width(14),
									style.Height(14),
									style.FontSize(14),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
									style.NoShrink(true),
								)
								ui.Text(n.Name).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(12.5),
									style.FontWeight(460),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
									style.Ellipsis("…"),
									style.Grow(1),
									style.MinWidth(0),
								)
								renderDiffDeltaPair(s.pal, n.Added, n.Removed, 12, 560)
							}).OnClick(func() {
								v.toggleTimelineDetails(dirKey)
							})
							if len(n.Children) > 0 {
								ui.Show(openFn, func() {
									ui.Column().Key(dirKey+"/children").Style(
										style.Width(style.Fill),
										style.Gap(1),
										style.Overflow(style.Clip),
										s.palStyle(func(p palette) style.Attr {
											if p.InstantTransition || s.reduceMotion() {
												return style.Attr{}
											}
											return style.Of(style.Enter(style.Opacity(0), style.Y(-4)), style.Exit(style.Opacity(0), style.Y(-4)),
												ui.Animate(&ui.Transition{
													Animation:    ui.Animation{Duration: 210 * time.Millisecond, Ease: motion.SoftEase},
													ExitDuration: 160 * time.Millisecond, ExitEase: motion.SoftEase, Opacity: true, Pose: true,
												}))
										}),
									).Children(func() {
										renderNodes(n.Children, depth+1)
									})
								})
							}
							continue
						}

						fileKey := row.key + "/file/" + n.Key
						leftPad := float32(6 + depth*16 + 19)
						if !hasDirs && depth == 0 {
							leftPad = 8
						}
						fileBtn := ui.ButtonBase().Key(fileKey).Label(n.Key).
							Style(
								style.Width(style.Fill),
								style.Height(28),
								style.Padding(0, 8, 0, leftPad),
								style.Gap(7),
								style.Radius(6),
								style.Justify(style.Start),
								style.Align(style.Center),
								style.Cursor(style.CursorPointer),
							)
						styleFileListAction(fileBtn, s.pal)
						fileBtn.Children(func() {
							fileIconView(n.Key, 14)
							ui.Text(n.Name).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(12),
								style.FontWeight(450),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true),
								style.Ellipsis("…"),
								style.Grow(1),
								style.MinWidth(0),
							)
							if n.Status == "A" || n.Status == "?" {
								ui.Text("A").Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(10),
									style.FontWeight(650),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })),
									style.Padding(0, 4.5),
									style.Radius(4),
									style.Background(s.palColor(func(p palette) style.Color { return p.SuccessSurface })),
									style.SingleLine(true),
									style.NoShrink(true),
								)
							} else if n.Status == "D" {
								ui.Text("D").Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(10),
									style.FontWeight(650),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })),
									style.Padding(0, 4.5),
									style.Radius(4),
									style.Background(s.palColor(func(p palette) style.Color { return p.DangerSurface })),
									style.SingleLine(true),
									style.NoShrink(true),
								)
							}
							if n.Binary {
								ui.Text(s.trSig("Binary")).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(11),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true),
									style.NoShrink(true),
								)
							} else {
								renderDiffDeltaPair(s.pal, n.Added, n.Removed, 12, 560)
							}
						}).OnClick(func() {
							s.openTurnChangesDiff(t, tc, n.Key)
						})
					}
				}
				renderNodes(tree, 0)
				if tc.TruncatedCount > 0 {
					ui.Row().Style(style.Width(style.Fill), style.Padding(4, 8, 2, 8)).Children(func() {
						ui.Text(func() string {
							_ = s.rxInit().language.Get()
							if s.isZH() {
								return fmt.Sprintf("…另有 %d 个文件", tc.TruncatedCount)
							}
							return fmt.Sprintf("…and %d more files", tc.TruncatedCount)
						}).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true),
						)
					})
				}
			})
		})
	}

	rev := v.turnChangesReveal[row.key]
	if rev == nil {
		renderCard()
		return
	}
	rev.rxInit()
	clip := ui.Column().Key(row.key+"/reveal-clip").Style(
		style.Width(style.Fill),
		style.NoShrink(true),
		style.Dynamic(func() style.Attr {
			if rev.revealPhase() != changesRevealing || s.reduceMotion() {
				return style.Of()
			}
			k := clamp01(rev.revealProgress())
			natH := rev.revealNaturalH()
			if natH > 0 {
				if k < 0.999 {
					return style.Of(style.Overflow(style.Clip), style.Height(natH*k))
				}
				return style.Of()
			}
			return style.Of(style.Overflow(style.Clip), style.Height(0))
		}),
	)
	var inner ui.Element
	clip.Children(func() {
		inner = ui.Column().Key(row.key+"/reveal-inner").Style(
			style.Width(style.Fill),
			style.NoShrink(true),
			ui.LiveOpacity(func() float32 {
				if rev.revealPhase() != changesRevealing || s.reduceMotion() {
					return 1
				}
				k := clamp01(rev.revealProgress())
				if k < 0.999 {
					return clamp01(k * 1.45)
				}
				return 1
			}),
			ui.LivePose(func() style.Transform {
				if rev.revealPhase() != changesRevealing || s.reduceMotion() {
					return style.Transform{}
				}
				k := clamp01(rev.revealProgress())
				if k < 0.999 {
					return style.Transform{Y: (1 - k) * 8}
				}
				return style.Transform{}
			}),
		)
		inner.Children(renderCard)
	})
	ui.Watch(inner.Size().Get, func(size, _ ui.Size) {
		if size.Height > 0 {
			rev.setNaturalH(size.Height)
		}
	})
}
