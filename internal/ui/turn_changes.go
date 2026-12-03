package ui

import (
	"fmt"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"kephal/internal/domain"
	"github.com/egoist/mygo/ui"
	"kephal/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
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
	lowerTitle := strings.ToLower(strings.TrimSpace(title))
	return title == "File changes" || lowerTitle == "edit" || lowerTitle == "write" || lowerTitle == "multiedit" ||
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
	s.prefs.ShowWorkspace = true
	pv := s.panel(t.ID)
	if t.HasGitBaseline() {
		s.page = wsPageChanges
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
	s.page = 0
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

func renderDiffDeltaPair(c *ui.Context, p palette, added, removed int, fontSize float32, fontWeight int) {
	if added <= 0 && removed <= 0 {
		return
	}
	pillStyle := p.Nebula && fontSize >= 12
	ui.Row(c).AlignItems(ui.Center).Gap(6).Shrink(0).Children(func() {
		if added > 0 {
			if pillStyle {
				addBg := p.Success.Alpha(0.11)
				addBd := p.Success.Alpha(0.24)
				if p.Dark {
					addBg = p.Success.Alpha(0.15)
					addBd = p.Success.Alpha(0.28)
				}
				ui.Row(c).Height(20).Padding(0, 6.5).Radius(10).Center().Shrink(0).
					Background(addBg).Border(1, addBd).Children(func() {
					ui.Text(c, fmt.Sprintf("+%d", added)).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(fontSize-1).FontWeight(fontWeight).
						TextColor(p.Success).SingleLine()
				})
			} else {
				ui.Text(c, fmt.Sprintf("+%d", added)).
					Font(p.CodeFont).FontFeatures("tnum").FontSize(fontSize).FontWeight(fontWeight).
					TextColor(p.Success).SingleLine()
			}
		}
		if removed > 0 {
			if pillStyle {
				delBg := p.Danger.Alpha(0.11)
				delBd := p.Danger.Alpha(0.24)
				if p.Dark {
					delBg = p.Danger.Alpha(0.15)
					delBd = p.Danger.Alpha(0.28)
				}
				ui.Row(c).Height(20).Padding(0, 6.5).Radius(10).Center().Shrink(0).
					Background(delBg).Border(1, delBd).Children(func() {
					ui.Text(c, fmt.Sprintf("-%d", removed)).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(fontSize-1).FontWeight(fontWeight).
						TextColor(p.Danger).SingleLine()
				})
			} else {
				ui.Text(c, fmt.Sprintf("-%d", removed)).
					Font(p.CodeFont).FontFeatures("tnum").FontSize(fontSize).FontWeight(fontWeight).
					TextColor(p.Danger).SingleLine()
			}
		}
	})
}

func (s *desktop) turnChangesCard(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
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
	allExpanded := hasDirs
	for _, k := range dirKeys {
		if !v.expanded[k] {
			allExpanded = false
			break
		}
	}

	cardBg := p.Surface.Alpha(0.42)
	cardBd := p.BorderSubtle
	if p.Nebula {
		if p.Dark {
			cardBg = ui.RGBA(255, 255, 255, 0.048)
			cardBd = ui.RGBA(255, 255, 255, 0.11)
		} else {
			cardBg = ui.RGBA(255, 255, 255, 0.42)
			cardBd = ui.RGBA(255, 255, 255, 0.72)
		}
	} else if !p.Dark {
		cardBg = p.PanelOpaque.Alpha(0.54)
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion || s.bgResumeSnap
	folderTr := traceCollapseTransition(p, reduceMotion)

	renderCard := func() {
		card := ui.Column(c.Key(row.key)).FillWidth().Margin(2, 0, 2, 0).Padding(7, 10, 7, 10).Gap(4).
			Radius(radiusCard).Background(cardBg).Border(1, cardBd)

		card.Children(func() {
			// Header row: "17 个已更改的文件  +425  -241              ↕  [diff] 打开差异"
			ui.Row(c).FillWidth().MinHeight(24).AlignItems(ui.Center).Gap(8).Children(func() {
				fileCount := len(tc.Files) + tc.TruncatedCount
				ui.Text(c, s.turnChangesTitle(fileCount)).
					FontSize(12.5).FontWeight(580).FontFeatures("tnum").
					TextColor(p.TextMuted).SingleLine()
				renderDiffDeltaPair(c, p, tc.Added, tc.Removed, 12, 580)

				ui.Spacer(c)

				if hasDirs {
					toggleTip := s.tr("Expand all")
					toggleIcon := kubai.ChevronsUpDown()
					if allExpanded {
						toggleTip = s.tr("Collapse all")
						toggleIcon = kubai.ChevronsDownUp()
					}
					toggleBtn := ui.ButtonBase(c.Key(row.key+"/toggle-all")).Label(toggleTip).
						Size(26, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
					icCol := p.IconMuted
					if toggleBtn.Hovered() {
						toggleBtn.Background(p.SurfaceHover)
						icCol = p.Text
					}
					toggleBtn.Children(func() {
						ui.Icon(c, toggleIcon).Size(13.5, 13.5).FontSize(13.5).TextColor(icCol)
					}).OnClick(func() {
						next := !allExpanded
						for _, k := range dirKeys {
							if next {
								v.expanded[k] = true
							} else {
								delete(v.expanded, k)
							}
						}
						v.list.HoldPlace()
					})
					overlay.Tooltip(c, toggleBtn, toggleTip, overlay.TooltipProps{})
				}

				diffBtn := ui.ButtonBase(c.Key(row.key+"/open-diff")).Label(s.tr("Open diff")).
					Height(24).Padding(0, 7).Gap(5).Radius(6).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				diffFg := p.TextMuted
				if diffBtn.Hovered() {
					diffBtn.Background(p.SurfaceHover)
					diffFg = p.Text
				}
				diffBtn.Children(func() {
					ui.Icon(c, kubai.FileDiff()).Size(13, 13).FontSize(13).TextColor(diffFg).Shrink(0)
					ui.Text(c, s.tr("Open diff")).FontSize(12).FontWeight(520).TextColor(diffFg).SingleLine()
				}).OnClick(func() {
					s.openTurnChangesDiff(t, tc, "")
				})
			})

			// Clean collapsible folder/file tree without vertical left rail line
			ui.Column(c.Key(row.key+"/tree")).FillWidth().Padding(2, 0, 0, 0).Gap(1).Children(func() {
				var renderNodes func(nodes []*changeTreeNode, depth int)
				renderNodes = func(nodes []*changeTreeNode, depth int) {
					for _, node := range nodes {
						n := node
						if n.IsDir {
							dirKey := row.key + "/dir/" + n.Key
							open := v.expanded[dirKey]
							leftPad := float32(6 + depth*16)
							dirBtn := ui.ButtonBase(c.Key(dirKey)).Label(n.Name).Expanded(open).
								FillWidth().Height(30).Padding(0, 8, 0, leftPad).Gap(7).Radius(6).
								Justify(ui.Start).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
							if dirBtn.Hovered() {
								dirBtn.Background(p.SurfaceHover)
							}
							prog := dirBtn.Animate("open", boolToF32(open), 140*time.Millisecond)
							dirBtn.Children(func() {
								ui.Icon(c, kubai.ChevronRight()).Size(12, 12).FontSize(12).
									TextColor(p.IconMuted).Shrink(0).Rotate(90 * prog)
								folderIcon := kubai.Folder()
								if open {
									folderIcon = kubai.FolderOpen()
								}
								ui.Icon(c, folderIcon).Size(14, 14).FontSize(14).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, n.Name).Font(p.CodeFont).FontSize(12.5).FontWeight(460).
									TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								renderDiffDeltaPair(c, p, n.Added, n.Removed, 12, 560)
							}).OnClick(func() {
								v.toggleTimelineDetails(dirKey)
							})
							if open && len(n.Children) > 0 {
								ui.Column(c.Key(dirKey+"/children")).FillWidth().Gap(1).Clip().
									Transition(folderTr).Children(func() {
									renderNodes(n.Children, depth+1)
								})
							}
							continue
						}

						fileKey := row.key + "/file/" + n.Key
						leftPad := float32(6 + depth*16 + 19)
						if !hasDirs && depth == 0 {
							leftPad = 8
						}
						fileBtn := ui.ButtonBase(c.Key(fileKey)).Label(n.Key).
							FillWidth().Height(28).Padding(0, 8, 0, leftPad).Gap(7).Radius(6).
							Justify(ui.Start).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if fileBtn.Hovered() {
							fileBtn.Background(p.SurfaceHover)
						}
						fileBtn.Children(func() {
							fileIconView(c, n.Key, 14)
							ui.Text(c, n.Name).Font(p.CodeFont).FontSize(12).FontWeight(450).
								TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							if n.Status == "A" || n.Status == "?" {
								ui.Text(c, "A").Font(p.CodeFont).FontSize(10).FontWeight(650).
									TextColor(p.Success).Padding(0, 4.5).Radius(4).Background(p.SuccessSurface).SingleLine().Shrink(0)
							} else if n.Status == "D" {
								ui.Text(c, "D").Font(p.CodeFont).FontSize(10).FontWeight(650).
									TextColor(p.Danger).Padding(0, 4.5).Radius(4).Background(p.DangerSurface).SingleLine().Shrink(0)
							}
							if n.Binary {
								ui.Text(c, s.tr("Binary")).Font(p.CodeFont).FontSize(11).
									TextColor(p.TextSubtle).SingleLine().Shrink(0)
							} else {
								renderDiffDeltaPair(c, p, n.Added, n.Removed, 12, 560)
							}
						}).OnClick(func() {
							s.openTurnChangesDiff(t, tc, n.Key)
						})
					}
				}
				renderNodes(tree, 0)
				if tc.TruncatedCount > 0 {
					moreText := fmt.Sprintf("…and %d more files", tc.TruncatedCount)
					if s.isZH() {
						moreText = fmt.Sprintf("…另有 %d 个文件", tc.TruncatedCount)
					}
					ui.Row(c).FillWidth().Padding(4, 8, 2, 8).Children(func() {
						ui.Text(c, moreText).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
					})
				}
			})
		})
	}

	if rev := v.turnChangesReveal[row.key]; rev != nil && rev.phase == changesRevealing && !reduceMotion {
		k := clamp01(rev.progress)
		clip := ui.Column(c.Key(row.key + "/reveal-clip")).FillWidth().Shrink(0)
		var inner ui.Element
		clip.Children(func() {
			inner = ui.Column(c.Key(row.key + "/reveal-inner")).FillWidth().Shrink(0)
			if k < 0.999 {
				inner.Opacity(clamp01(k*1.45)).Translate(0, (1-k)*8)
			}
			inner.Children(renderCard)
		})
		if h := inner.Bounds().H; h > 0 {
			rev.naturalH = h
		}
		if rev.naturalH > 0 {
			if k < 0.999 {
				clip.ClipY().Height(rev.naturalH * k)
			}
		} else {
			clip.ClipY().Height(0)
		}
		return
	}
	renderCard()
}
