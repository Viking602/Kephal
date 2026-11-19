package ui

import (
	"fmt"
	"path"
	"strings"

	"akivli/internal/app"
	"akivli/internal/domain"
	"akivli/internal/workspace"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func (s *desktop) workspace(c *ui.Context, p palette, t domain.Thread) {
	pv := s.panel(t.ID)
	ui.Column(c.Key(t.ID + "/workspace")).Fill().Grow(1).MinWidth(0).MinHeight(0).
		Background(p.Sidebar).BorderWidth(0, 0, 0, 1).BorderColor(p.SidebarBorder).Children(func() {
		// Inspector header
		ui.Column(c).Padding(10, 12, 8, 12).Gap(8).Shrink(0).BorderWidth(0, 0, 1, 0).BorderColor(p.SidebarBorder).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, lucide.GitBranch()).FontSize(13).TextColor(p.Accent).Shrink(0)
				label := s.tr("Workspace")
				if t.Branch != "" {
					label = t.Branch
				}
				ui.Text(c, label).Font("monospace").FontSize(12).FontWeight(600).TextColor(p.Text).
					SingleLine().Ellipsis("…").Grow(1).MinWidth(0).Selectable()
				if t.Worktree != "" {
					cp := action.CopyButton(c.Key("copy-worktree"), t.Worktree, action.CopyButtonProps{Size: ltheme.Small})
					overlay.Tooltip(c, cp, s.tr("Copy worktree path"), overlay.TooltipProps{})
				}
				toolbarIconBtn(c, p, "close-workspace", s.tr("Hide workspace"), "mod+\\", lucide.X(), false, false).
					OnClick(func() { s.prefs.ShowWorkspace = false })
			})

			if t.Worktree != "" {
				ui.Text(c, t.Worktree).Font("monospace").FontSize(10.5).TextColor(p.TextSubtle).
					SingleLine().Ellipsis("…").MinWidth(0).Tooltip(t.Worktree)
			}

			if project := s.projectFor(t.ProjectID); project.HasChanges {
				tag := display.Tag(c, s.tr("Original checkout has changes"), display.TagProps{
					Color: display.TagWarning,
					Icon:  lucide.TriangleAlert(),
					Size:  ltheme.Small,
				})
				overlay.Tooltip(c, tag, s.tr("The imported repository has local changes. This worktree starts from its committed baseline."), overlay.TooltipProps{})
			}

			// Compact T3 Code pill tab strip with live badges
			tabs := []struct {
				label string
				icon  *ui.SVG
				badge string
			}{
				{s.tr("Files"), lucide.Folder(), ""},
				{s.tr("Changes"), lucide.FileDiff(), countBadge(len(pv.changes))},
				{s.tr("Runs"), lucide.Activity(), ""},
				{s.tr("Handoffs"), lucide.GitPullRequest(), countBadge(len(s.snapshot.Tasks))},
				{s.tr("Browser"), lucide.Globe(), ""},
			}
			ui.Row(c.Key("workspace-tabs")).FillWidth().Padding(3).Gap(2).Radius(8).
				Background(p.Canvas).Border(1, p.BorderSubtle).Wrap().Children(func() {
				for i, tab := range tabs {
					idx := i
					active := s.page == idx
					b := ui.ButtonBase(c.Key(fmt.Sprintf("ws-tab-%d", idx))).Label(tab.label).
						Height(26).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).
						Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					fg := p.TextMuted
					if active {
						b.Background(p.SurfaceHover).Border(1, p.Border)
						fg = p.Text
					} else if b.Hovered() {
						b.Background(p.Surface)
						fg = p.Text
					}
					b.Children(func() {
						ui.Icon(c, tab.icon).FontSize(12.5).TextColor(fg).Shrink(0)
						ui.Text(c, tab.label).FontSize(11.5).FontWeight(540).TextColor(fg).SingleLine()
						if tab.badge != "" {
							ui.Text(c, tab.badge).FontSize(10).FontWeight(620).FontFeatures("tnum").
								TextColor(p.Accent).Padding(0, 4).Radius(999).Background(p.AccentSurface).SingleLine()
						}
					}).OnClick(func() {
						s.page = idx
						s.refreshPanel()
					})
				}
			})
		})

		if pv.issue != "" {
			ui.Column(c).Padding(8, 12, 0, 12).Shrink(0).Children(func() {
				feedback.Alert(c, pv.issue, feedback.AlertProps{
					Type:       feedback.Warning,
					Variant:    feedback.Soft,
					Selectable: true,
				})
			})
		}

		switch s.page {
		case 0:
			s.filePanel(c, p, t, pv)
		case 1:
			s.diffPanel(c, p, t, pv)
		case 2:
			s.runPanel(c, p, t)
		case 3:
			s.tasks(c, p, t)
		case 4:
			s.browser(c, p, t, &pv.browser)
		}
	})
}

func countBadge(n int) string {
	if n <= 0 {
		return ""
	}
	return fmt.Sprint(n)
}

func (s *desktop) refreshPanel() {
	if s.selected == "" {
		return
	}
	pv := s.panel(s.selected)
	switch s.page {
	case 0:
		s.loadFiles(s.selected, pv.dir)
	case 1:
		s.loadChanges(true)
	}
}

func (s *desktop) loadFiles(id, dir string) {
	pv := s.panel(id)
	pv.dir, pv.busy, pv.issue = dir, true, ""
	if s.ctx == nil {
		pv.busy = false
		return
	}
	go func() {
		var nodes []workspace.FileNode
		err := s.client.Call(s.ctx, "files", "", app.FileParams{ThreadID: id, Path: dir}, &nodes)
		s.post(func() {
			if pv.dir != dir {
				return
			}
			pv.busy = false
			if err != nil {
				pv.issue = err.Error()
				return
			}
			pv.files, pv.loaded = nodes, true
		})
	}()
}

func (s *desktop) filePanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	if pv.edit != nil || pv.file.Binary {
		s.fileEditor(c, p, t, pv)
		return
	}
	ui.Row(c).Padding(8, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		toolbarIconBtn(c, p, "file-up", s.tr("Parent folder"), "", lucide.ArrowLeft(), false, pv.dir == ".").
			OnClick(func() { s.loadFiles(t.ID, path.Dir(pv.dir)) })
		dirLabel := pv.dir
		if dirLabel == "." {
			dirLabel = "/"
		}
		ui.Text(c, dirLabel).Font("monospace").FontSize(11.5).TextColor(p.TextMuted).Grow(1).SingleLine().Ellipsis("…")
		toolbarIconBtn(c, p, "file-refresh", s.tr("Refresh"), "", lucide.RefreshCw(), false, pv.busy).
			OnClick(func() { s.loadFiles(t.ID, pv.dir) })
	})
	if len(pv.files) == 0 && !pv.busy && pv.loaded {
		display.Empty(c, display.EmptyProps{
			Icon:  lucide.Folder(),
			Title: s.tr("This folder is empty."),
		})
		return
	}
	ui.List(c.Key("file-list-"+pv.dir), &pv.fileList, len(pv.files), func(i int) {
		f := pv.files[i]
		row := ui.ButtonBase(c.Key(f.Path)).Label(f.Name).FillWidth().MinHeight(32).Padding(5, 10).
			Justify(ui.Start).Radius(7).Gap(8).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if row.Hovered() {
			row.Background(p.SidebarRowHover)
		}
		row.Children(func() {
			if f.Directory {
				ui.Icon(c, lucide.Folder()).FontSize(14).TextColor(p.Accent).Shrink(0)
			} else {
				ui.Icon(c, lucide.File()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
			}
			ui.Text(c, f.Name).FontSize(12.5).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
			if f.Directory {
				ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			}
		}).OnClick(func() {
			if f.Directory {
				s.loadFiles(t.ID, f.Path)
			} else {
				s.openFile(t.ID, f.Path)
			}
		})
	}).Grow(1).MinHeight(0).Padding(6, 8)
}

func (s *desktop) openFile(id, name string) {
	pv := s.panel(id)
	pv.issue, pv.busy, pv.requestFile = "", true, name
	if s.ctx == nil {
		pv.busy = false
		return
	}
	go func() {
		var result workspace.File
		err := s.client.Call(s.ctx, "file", "", app.FileParams{ThreadID: id, Path: name}, &result)
		s.post(func() {
			if pv.requestFile != name {
				return
			}
			pv.busy = false
			if err != nil {
				pv.issue = err.Error()
				return
			}
			pv.file, pv.edit = result, nil
			if !result.Binary {
				buf := editor.NewBuffer(result.Text)
				buf.SetLanguage(editor.LanguageFor(result.Path))
				pv.edit = &editor.State{Buffer: buf, SoftWrap: true}
			}
		})
	}()
}

func (s *desktop) fileEditor(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	dirty := pv.edit != nil && pv.edit.Buffer.Modified()
	ui.Row(c).Padding(6, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		toolbarIconBtn(c, p, "file-close", s.tr("Back to files"), "", lucide.ChevronLeft(), false, false).OnClick(func() {
			closeFile := func() { pv.file, pv.edit, pv.issue, pv.requestFile = workspace.File{}, nil, "", "" }
			if dirty {
				s.ask(s.tr("Discard unsaved edits?"), closeFile)
			} else {
				closeFile()
			}
		})
		ui.Row(c).Gap(6).AlignItems(ui.Center).Grow(1).MinWidth(0).Children(func() {
			ui.Text(c, path.Base(pv.file.Path)).Font("monospace").FontSize(12).FontWeight(560).
				TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
			if dirty {
				ui.Box(c).Size(7, 7).Radius(3.5).Background(p.Warning).Shrink(0)
			}
		})
		toolbarIconBtn(c, p, "reload-file", s.tr("Reload"), "", lucide.RefreshCw(), false, pv.busy).OnClick(func() {
			reload := func() { s.openFile(t.ID, pv.file.Path) }
			if dirty {
				s.ask(s.tr("Discard unsaved edits?"), reload)
			} else {
				reload()
			}
		})
		lobeBtn(c, p, "save-file", s.tr("Save"), btnOpts{
			Variant:  action.Primary,
			Size:     ltheme.Small,
			Disabled: !dirty || pv.saving,
			Loading:  pv.saving,
		}).OnClick(func() { s.saveFile(t.ID, pv) })
	})
	if pv.file.Binary {
		display.Empty(c, display.EmptyProps{
			Icon:  lucide.File(),
			Title: s.tr("This file is binary."),
		})
		return
	}
	pv.edit.Theme = p.editorTheme(c.Theme())
	editor.View(c.Key(pv.file.Path), pv.edit).Grow(1).FillWidth().MinHeight(0)
}

func (s *desktop) saveFile(id string, pv *panelView) {
	if pv.edit == nil || pv.saving {
		return
	}
	state := pv.edit
	text := state.Buffer.String()
	var f workspace.File
	pv.saving, pv.issue = true, ""
	s.call("file.save", app.SaveParams{ThreadID: id, Path: pv.file.Path, Digest: pv.file.Digest, Text: text}, &f, func(err error) {
		pv.saving = false
		if pv.edit != state {
			return
		}
		if err != nil {
			pv.issue = err.Error()
			return
		}
		pv.file = f
		if state.Buffer.String() == text {
			state.Buffer.MarkSaved()
		}
	})
}

func (s *desktop) loadChanges(force bool) {
	id := s.selected
	pv := s.panel(id)
	if pv.listingChanges && !force {
		return
	}
	pv.listingChanges, pv.issue = true, ""
	if s.ctx == nil {
		pv.listingChanges = false
		return
	}
	go func() {
		var changes []workspace.Change
		err := s.client.Call(s.ctx, "changes", "", app.FileParams{ThreadID: id}, &changes)
		s.post(func() {
			pv.listingChanges = false
			if err != nil {
				pv.issue = err.Error()
				return
			}
			pv.changes = changes
			if pv.diffPath != "" {
				for _, change := range changes {
					if change.Path == pv.diffPath {
						s.openDiff(id, pv.diffPath)
						return
					}
				}
				pv.diff, pv.diffPath, pv.binaryDiff = nil, "", false
			}
		})
	}()
}

func (s *desktop) openDiff(id, name string) {
	pv := s.panel(id)
	pv.diffPath, pv.issue = name, ""
	if s.ctx == nil {
		return
	}
	go func() {
		var f workspace.FileDiff
		err := s.client.Call(s.ctx, "diff", "", app.FileParams{ThreadID: id, Path: name}, &f)
		s.post(func() {
			if pv.diffPath != name {
				return
			}
			if err != nil {
				pv.diff, pv.issue = nil, err.Error()
				return
			}
			pv.binaryDiff = f.Binary
			old, after := editor.NewBuffer(f.Before), editor.NewBuffer(f.After)
			language := editor.LanguageFor(f.Path)
			old.SetLanguage(language)
			after.SetLanguage(language)
			layoutMode := editor.DiffUnified
			if s.prefs.DiffSplit {
				layoutMode = editor.DiffSplit
			}
			pv.diff = &editor.DiffState{Old: old, New: after, Layout: layoutMode, Wrap: true}
		})
	}()
}

func gitStatusColor(status string) display.TagColor {
	switch strings.TrimSpace(status) {
	case "A", "?", "??":
		return display.TagSuccess
	case "D":
		return display.TagError
	case "R", "C":
		return display.TagInfo
	default:
		return display.TagWarning
	}
}

func (s *desktop) diffPanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	ui.Row(c).Padding(7, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		if pv.diffPath != "" {
			toolbarIconBtn(c, p, "changes-back", s.tr("Back to changes"), "", lucide.ChevronLeft(), false, false).
				OnClick(func() { pv.diff, pv.diffPath, pv.binaryDiff = nil, "", false })
			ui.Text(c, pv.diffPath).Font("monospace").FontSize(11.5).FontWeight(550).TextColor(p.Text).
				Grow(1).SingleLine().Ellipsis("…").MinWidth(0)
			diffIcon := lucide.Columns2()
			diffTip := s.tr("Split diff")
			if s.prefs.DiffSplit {
				diffIcon = lucide.AlignLeft()
				diffTip = s.tr("Unified diff")
			}
			toolbarIconBtn(c, p, "toggle-diff-layout", diffTip, "", diffIcon, s.prefs.DiffSplit, false).OnClick(func() {
				s.prefs.DiffSplit = !s.prefs.DiffSplit
			})
		} else {
			ui.Text(c, fmt.Sprintf("%d %s", len(pv.changes), s.tr("changed files"))).FontSize(12).FontWeight(540).TextColor(p.TextMuted).Grow(1)
		}
		toolbarIconBtn(c, p, "refresh-changes", s.tr("Refresh"), "", lucide.RefreshCw(), false, pv.listingChanges).
			OnClick(func() { s.loadChanges(false) })
	})

	if pv.binaryDiff {
		display.Empty(c, display.EmptyProps{
			Icon:  lucide.FileDiff(),
			Title: s.tr("Binary file changed."),
		})
		return
	}
	if pv.diff != nil {
		if s.prefs.DiffSplit {
			pv.diff.Layout = editor.DiffSplit
		} else {
			pv.diff.Layout = editor.DiffUnified
		}
		pv.diff.Theme = p.editorTheme(c.Theme())
		editor.DiffView(c.Key(pv.diffPath), pv.diff).Grow(1).FillWidth().MinHeight(0)
		return
	}
	if pv.diffPath == "" {
		if len(pv.changes) == 0 && !pv.listingChanges {
			display.Empty(c, display.EmptyProps{
				Icon:        lucide.CircleCheck(),
				Title:       s.tr("Working tree clean"),
				Description: s.tr("Modified files in this session's worktree will appear here."),
			})
			return
		}
		ui.List(c.Key("changes-list"), &pv.changeList, len(pv.changes), func(i int) {
			change := pv.changes[i]
			base := path.Base(change.Path)
			dir := path.Dir(change.Path)
			row := ui.ButtonBase(c.Key(change.Path)).Label(change.Path).FillWidth().MinHeight(36).Padding(6, 10).
				Justify(ui.Start).Radius(7).Gap(8).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
			if row.Hovered() {
				row.Background(p.SidebarRowHover)
			}
			row.Children(func() {
				display.Tag(c, change.Status, display.TagProps{
					Color: gitStatusColor(change.Status),
					Size:  ltheme.Small,
				}).Font("monospace")
				ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
					ui.Text(c, base).FontSize(12.5).FontWeight(550).TextColor(p.Text).SingleLine().Ellipsis("…")
					if dir != "." && dir != "" {
						ui.Text(c, dir).Font("monospace").FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					}
				})
			}).OnClick(func() { s.openDiff(t.ID, change.Path) })
		}).Grow(1).MinHeight(0).Padding(6, 8)
	}
}

func (s *desktop) runPanel(c *ui.Context, p palette, t domain.Thread) {
	ui.Scroll(c).Grow(1).MinHeight(0).Padding(10, 12).Children(func() {
		ui.Column(c).Gap(8).FillWidth().Children(func() {
			count := 0
			for _, r := range s.snapshot.Runs {
				if r.ThreadID != t.ID {
					continue
				}
				runItem := r
				count++
				ui.Column(c.Key(runItem.ID)).Gap(6).Padding(10, 12).Radius(10).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					name := s.tr("Agent turn")
					switch runItem.Kind {
					case "check":
						name = s.tr("Verification command")
					case "browser":
						name = s.tr("Browser check")
					case "review":
						name = s.tr("Claude review")
					}
					ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
						switch runItem.Kind {
						case "check":
							ui.Icon(c, lucide.Terminal()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
						case "browser":
							runtimeLogo(c, "chrome", 14)
						case "review":
							runtimeLogo(c, "claude", 14)
						default:
							runtimeLogo(c, t.Runtime, 14)
						}
						ui.Text(c, name).FontSize(12.5).FontWeight(600).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
						ui.Text(c, runItem.CreatedAt.Local().Format("15:04")).Font("monospace").FontFeatures("tnum").
							FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					})
					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						display.Tag(c, s.state(runItem.State), display.TagProps{
							Color: s.stateTagColor(runItem.State),
							Size:  ltheme.Small,
							Round: true,
						})
						if runItem.ArtifactID != "" {
							ui.Text(c, runItem.ArtifactID[:min(12, len(runItem.ArtifactID))]).Font("monospace").
								FontSize(10.5).TextColor(p.TextSubtle).Padding(2, 6).Radius(5).Background(p.Surface).Selectable()
						}
					})
					if runItem.Detail != "" {
						ui.Text(c, runItem.Detail).FontSize(12).LineHeight(1.45).Selectable().TextColor(p.TextMuted)
					}
					if runItem.State == domain.Queued {
						lobeBtn(c, p, "withdraw-"+runItem.ID, s.tr("Withdraw"), btnOpts{
							Variant: action.Text,
							Size:    ltheme.Small,
							Danger:  true,
						}).AlignSelf(ui.Start).OnClick(func() { s.changeRun("run.cancel", runItem.ID) })
					}
				})
			}
			if count == 0 {
				display.Empty(c, display.EmptyProps{
					Icon:  lucide.Activity(),
					Title: s.tr("No runs yet."),
				})
			}
		})
	})
}

func (s *desktop) checkBar(c *ui.Context, p palette, t domain.Thread) {
	pv := s.panel(t.ID)
	ui.Column(c.Key("checks-"+t.ID)).Gap(10).Grow(1).MinHeight(0).Padding(10, 14).Children(func() {
		if t.TaskID != "" {
			feedback.Alert(c, s.tr("This task runs its saved verification command automatically."), feedback.AlertProps{
				Type:    feedback.Info,
				Variant: feedback.Soft,
			})
		} else {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Children(func() {
					field.Input(c.Key("check-input"), &pv.check, field.InputProps{
						Placeholder: "go test ./...",
						Prefix:      lucide.Terminal(),
						Variant:     field.InputOutlined,
						Size:        ltheme.Middle,
					}).Label(s.tr("Verification command")).Font("monospace")
				})
				lobeBtn(c, p, "run-check", s.tr("Run check"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Middle,
					Icon:     lucide.Play(),
					Disabled: len(pv.check) > app.MaxInput || strings.TrimSpace(pv.check) == "" || !s.connected,
				}).OnClick(func() {
					command := pv.check
					s.call("run.check", app.TextParams{ThreadID: t.ID, Text: command}, nil, func(err error) {
						if err == nil && pv.check == command {
							pv.check = ""
						}
					})
				})
			})
		}

		// Recent verification checks in this session
		ui.Scroll(c.Key("recent-checks")).Grow(1).MinHeight(0).FillWidth().Children(func() {
			ui.Column(c).Gap(6).FillWidth().Children(func() {
				shown := 0
				for _, r := range s.snapshot.Runs {
					if r.ThreadID != t.ID || r.Kind != "check" {
						continue
					}
					shown++
					ui.Row(c.Key("chk-"+r.ID)).Padding(7, 10).Gap(8).Radius(8).AlignItems(ui.Center).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						display.Tag(c, s.state(r.State), display.TagProps{
							Color: s.stateTagColor(r.State),
							Size:  ltheme.Small,
							Round: true,
						})
						cmdText := r.Input
						if cmdText == "" {
							cmdText = r.Detail
						}
						ui.Text(c, cmdText).Font("monospace").FontSize(12).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						ui.Text(c, r.CreatedAt.Local().Format("15:04")).Font("monospace").FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					})
				}
				if shown == 0 {
					ui.Text(c, s.tr("Run a verification command to record exit code, output, and worktree snapshot.")).
						FontSize(12).TextColor(p.TextSubtle)
				}
			})
		})
	})
}
