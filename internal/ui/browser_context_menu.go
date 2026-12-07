package ui

import (
	"fmt"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/browser/policy"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type browserMenuID struct{ tab, menu uint64 }

func (v *browserView) contextMenu(tab browser.TabRecord) *browser.PageContextMenu {
	if menu := tab.ContextMenu; menu != nil && v.lastContextMenu != (browserMenuID{tab.Snapshot.TabID, menu.ID}) {
		return menu
	}
	return nil
}

func (s *desktop) finishBrowserContextMenu(v *browserView, tabID, menuID uint64, command string) {
	key := browserMenuID{tabID, menuID}
	if v.lastContextMenu == key {
		return
	}
	v.lastContextMenu = key
	v.bump()
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		err := s.client.Call(s.ctx, "browser.context_menu", "", app.BrowserContextMenuParams{
			TabID: tabID, ID: menuID, Action: command,
		}, nil)
		if err != nil && command != "dismiss" {
			s.postBrowser(v, func() {
				v.issue = err.Error()
				v.bump()
			})
		}
	}()
}

func browserMenuOrigin(pointer, viewport, size float32) float32 {
	edge := min(float32(6), viewport/2)
	if pointer+size > viewport-edge {
		pointer -= size
	}
	return min(max(edge, pointer), max(edge, viewport-size-edge))
}

func (s *desktop) browserPageContextMenu(t domain.Thread, v *browserView, tab browser.TabRecord, menu *browser.PageContextMenu) {
	c := ui.Current()
	tabID := tab.Snapshot.TabID
	run := func(command string) {
		s.finishBrowserContextMenu(v, tabID, menu.ID, command)
		s.bumpBrowserView(t.ID, v)
	}
	type menuAction struct {
		label, hotkey string
		icon          *ui.SVG
		disabled      bool
		run           func()
	}
	var groups [][]menuAction
	copyItem := func(label, hotkey, value string, disabled bool) menuAction {
		return menuAction{label, hotkey, kubai.Copy(), disabled, func() {
			c.Clipboard().SetText(value)
			run("dismiss")
		}}
	}
	cmdItem := func(label, hotkey, command string, icon *ui.SVG, disabled bool) menuAction {
		return menuAction{label, hotkey, icon, disabled, func() { run(command) }}
	}
	if _, ok := policy.DestinationOrigin(menu.Link); ok {
		groups = append(groups, []menuAction{
			cmdItem("Open link in new tab", "", "open_link", kubai.ExternalLink(), false),
			copyItem("Copy link", "", menu.Link, false),
			cmdItem("Save link as…", "", "save_link", kubai.Download(), false),
		})
	}
	if _, ok := policy.DestinationOrigin(menu.Image); ok {
		groups = append(groups, []menuAction{
			cmdItem("Open image in new tab", "", "open_image", kubai.Image(), false),
			copyItem("Copy image address", "", menu.Image, false),
			cmdItem("Save image as…", "", "save_image", kubai.Download(), false),
		})
	}
	if menu.Edit {
		// These bits match cef_context_menu_edit_state_flags_t. Older engines
		// omit EditFlags, so keep their text-based edit menu available.
		const (
			canUndo      = 1 << 0
			canRedo      = 1 << 1
			canCut       = 1 << 2
			canCopy      = 1 << 3
			canPaste     = 1 << 4
			canSelectAll = 1 << 6
		)
		unavailable := func(flag uint32) bool {
			return menu.EditFlags != nil && *menu.EditFlags&flag == 0
		}
		groups = append(groups, []menuAction{
			cmdItem("Undo", "Ctrl+Z", "undo", kubai.RotateCcw(), unavailable(canUndo)),
			cmdItem("Redo", "Ctrl+Shift+Z", "redo", kubai.RotateCw(), unavailable(canRedo)),
			cmdItem("Cut", "Ctrl+X", "cut", kubai.Pencil(), unavailable(canCut) || menu.Text == ""),
			copyItem("Copy", "Ctrl+C", menu.Text, unavailable(canCopy) || menu.Text == ""),
			cmdItem("Paste", "Ctrl+V", "paste", kubai.FileText(), unavailable(canPaste)),
			cmdItem("Select all", "Ctrl+A", "selectAll", kubai.Square(), unavailable(canSelectAll)),
		})
	} else if menu.Text != "" {
		groups = append(groups, []menuAction{copyItem("Copy", "Ctrl+C", menu.Text, false)})
	}
	if len(groups) == 0 {
		navigate := func(action string) func() {
			return func() {
				run("dismiss")
				s.browserTabAction(t.ID, v, tabID, action, false)
			}
		}
		groups = append(groups, []menuAction{
			{"Back", "", kubai.ArrowLeft(), !tab.Snapshot.CanGoBack, navigate("back")},
			{"Forward", "", kubai.ArrowRight(), !tab.Snapshot.CanGoForward, navigate("forward")},
			{"Reload", "Ctrl+R", kubai.RotateCw(), false, navigate("reload")},
		})
		groups = append(groups, []menuAction{
			{"Print page", "Ctrl+P", kubai.FileText(), !v.engine.CEF, func() {
				run("dismiss")
				s.browserNativeAction(v, tabID, "print", false)
			}},
			{"Save page as PDF", "", kubai.Download(), false, func() {
				run("dismiss")
				s.saveBrowserPDF(v, tab)
			}},
		})
	}
	groups = append(groups, []menuAction{cmdItem("Inspect element", "", "inspect", kubai.Code(), false)})

	width, height, _ := s.browserSurface.preferredViewport()
	panelWidth := s.browserPopoverWidth(236)
	contentHeight := float32(10 + 9*(len(groups)-1))
	for _, group := range groups {
		contentHeight += float32(30 * len(group))
	}
	maxHeight := max(float32(1), height-12)
	left := browserMenuOrigin(float32(menu.X), width, panelWidth)
	top := browserMenuOrigin(float32(menu.Y), height, min(maxHeight, contentHeight))

	open := ui.NewSignal(true)
	popup := ui.MenuBase(open)
	popup.Trigger.Key(fmt.Sprintf("browser-page-menu-anchor-%d-%d", tabID, menu.ID)).
		IgnoreInput(true).TabStop(false).AccessHidden(true).
		Style(
			style.Position(style.Absolute),
			style.Left(left),
			style.Top(top),
			style.Width(0),
			style.Height(0),
		)
	ui.Watch(open.Get, func(isOpen, _ bool) {
		if !isOpen {
			run("dismiss")
		}
	})
	popup.Popup(func(panel ui.Element) {
		panel.Label(s.trSig("Page menu")).Style(
			style.MaxHeight(maxHeight),
			style.Overflow(style.Clip),
		)
		s.styleBrowserPopover(panel, 236, 5)
		for i, group := range groups {
			if i > 0 {
				browserMenuDivider(s.pal)
			}
			for _, item := range group {
				s.browserMenuItem(popup, item.label, item.hotkey, item.icon, item.disabled, item.run)
			}
		}
	}, ui.Placement{Side: ui.SideBottom, Align: style.Start, Offset: 0, EdgeMargin: 6})
}
