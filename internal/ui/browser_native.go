package ui

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
)

func (s *desktop) openChrome(v *browserView, urls []string, private bool) {
	go func() {
		if err := browser.OpenChrome(urls, private); err != nil {
			s.postBrowser(v, func() { v.issue = err.Error() })
		}
	}()
}

func (s *desktop) browserNativeAction(v *browserView, tabID uint64, command string, active bool) {
	if !v.engine.CEF || !s.connected || s.ctx == nil {
		return
	}
	go func() {
		err := s.client.Call(s.ctx, "browser.native_action", "", app.BrowserNativeParams{
			TabID: tabID, Action: command, Active: active,
		}, nil)
		if err != nil {
			s.postBrowser(v, func() { v.issue = err.Error() })
		}
	}()
}

func (s *desktop) saveBrowserPDF(v *browserView, tab browser.TabRecord) {
	name := strings.Map(func(r rune) rune {
		if r < 32 || strings.ContainsRune("<>:\"/\\|?*", r) {
			return '_'
		}
		return r
	}, s.browserTabTitle(tab))
	s.browserSaveFile(v, "browser.save_pdf", s.tr("Save page as PDF"), name+".pdf",
		app.BrowserSaveParams{TabID: tab.Snapshot.TabID})
}

func (s *desktop) browserSaveFile(v *browserView, method, title, name string, req app.BrowserSaveParams) {
	if !s.connected || s.ctx == nil {
		return
	}
	parent := s.win
	go func() {
		dir, _ := os.UserHomeDir()
		dir = filepath.Join(dir, "Downloads")
		if stat, err := os.Stat(dir); err != nil || !stat.IsDir() {
			dir = filepath.Dir(dir)
		}
		path, err := mygo.Dialog.Save(mygo.SaveDialogOptions{
			Parent: parent, Title: title, DefaultPath: filepath.Join(dir, name), CreateDirectories: true,
		})
		if err == nil && path != "" {
			req.Path = path
			err = s.client.Call(s.ctx, method, "", req, nil)
		}
		if err != nil {
			s.postBrowser(v, func() { v.issue = err.Error() })
		}
	}()
}

func (s *desktop) browserDownloadAction(v *browserView, file browser.DownloadFile, command string) {
	req := app.BrowserSaveParams{TabID: file.TabID, ID: file.ID, Action: command}
	if command == "save" {
		name := strings.TrimSpace(filepath.Base(strings.ReplaceAll(file.Name, "\\", "/")))
		if name == "" || name == "." || name == ".." || name == "/" || name == "\\" {
			name = "download"
		}
		s.browserSaveFile(v, "browser.download_action", s.tr("Save download"), name, req)
		return
	}
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		if err := s.client.Call(s.ctx, "browser.download_action", "", req, nil); err != nil {
			s.postBrowser(v, func() { v.issue = err.Error() })
		}
	}()
}

func (s *desktop) browserAnswerFilePicker(v *browserView, tabID uint64, request browser.PageFilePicker, choose bool) {
	if v.filePickerBusy || !s.connected || s.ctx == nil {
		return
	}
	v.filePickerBusy = true
	parent, openTitle, saveTitle := s.win, s.tr("Choose files"), s.tr("Save as…")
	filter := mygo.FileFilter{Name: s.tr("Accepted file types")}
	for _, format := range request.Accept {
		if ext, ok := strings.CutPrefix(format, "."); ok && ext != "" {
			filter.Extensions = append(filter.Extensions, ext)
		} else if strings.Contains(format, "/") {
			filter.MIMETypes = append(filter.MIMETypes, format)
		}
	}
	var filters []mygo.FileFilter
	if len(filter.Extensions)+len(filter.MIMETypes) > 0 {
		filters = []mygo.FileFilter{filter}
	}
	go func() {
		var paths []string
		var err error
		if choose {
			if request.Mode == "save" {
				name := filepath.Base(request.Name)
				if name == "." || name == ".." {
					name = ""
				}
				path, saveErr := mygo.Dialog.Save(mygo.SaveDialogOptions{
					Parent: parent, Title: saveTitle, DefaultPath: name, Filters: filters,
				})
				if path != "" {
					paths = []string{path}
				}
				err = saveErr
			} else {
				paths, err = mygo.Dialog.Open(mygo.OpenDialogOptions{
					Parent: parent, Title: openTitle, Filters: filters,
					Multiple: request.Mode == "multiple",
				})
			}
		}
		answerErr := s.client.Call(s.ctx, "browser.file_picker", "", app.BrowserFilePickerParams{
			TabID: tabID, ID: request.ID, Paths: paths,
		}, nil)
		s.postBrowser(v, func() {
			v.filePickerBusy = false
			if err != nil {
				v.issue = err.Error()
			} else if answerErr != nil {
				v.issue = answerErr.Error()
			}
		})
	}()
}

func (s *desktop) browserFilePickerBar(c *ui.Context, p palette, v *browserView, tab browser.TabRecord) {
	request := *tab.FilePicker
	tabID := tab.Snapshot.TabID
	label, note := "Choose files", "Page file chooser"
	if request.Mode == "folder" {
		label, note = "Open in Google Chrome", "Upload folder"
	} else if request.Mode == "save" {
		label = "Save as…"
	}
	browserNoticeRow(c, p, "browser-file-picker", s.tr(note), kubai.Paperclip(), false, func() {
		nebulaSecondaryButton(c, p, "browser-file-picker-cancel", s.tr("Cancel"), nil, 26, v.filePickerBusy,
			func() { s.browserAnswerFilePicker(v, tabID, request, false) })
		nebulaGradientButton(c, p, "browser-file-picker-choose", s.tr(label), nil, 26, v.filePickerBusy || isAgentPromptGuarded(tab),
			func() {
				if request.Mode == "folder" {
					s.openChrome(v, []string{tab.Snapshot.URL}, tab.Snapshot.Context.Kind == "private")
					s.browserAnswerFilePicker(v, tabID, request, false)
				} else {
					s.browserAnswerFilePicker(v, tabID, request, true)
				}
			})
	})
}

func (s *desktop) browserDownloadRow(c *ui.Context, p palette, v *browserView, file browser.DownloadFile) {
	name := file.Name
	if name == "" {
		name = s.tr("Download")
	}
	inProgress := file.State == browser.DownloadPending || file.State == browser.DownloadPaused
	meta := ""
	if file.Bytes > 0 {
		meta = formatByteSize(int64(file.Bytes))
	}
	fraction := float32(0)
	if inProgress && file.Total > 0 {
		fraction = float32(file.Bytes) / float32(file.Total)
		meta = fmt.Sprintf("%s / %s", formatByteSize(int64(file.Bytes)), formatByteSize(int64(file.Total)))
	}
	statusColor := p.TextMuted
	switch file.State {
	case browser.DownloadPaused:
		if meta == "" {
			meta = s.tr("Paused")
		} else {
			meta = s.tr("Paused") + " · " + meta
		}
	case browser.DownloadFailed:
		meta, statusColor = s.tr("Download failed"), p.Danger
	case browser.DownloadCanceled:
		meta = s.tr("Canceled")
	}
	ui.Row(c.Key(fmt.Sprintf("browser-download-%d-%s-%s", file.TabID, file.ID, file.Path))).FillWidth().
		MinWidth(0).Padding(8).Gap(9).AlignItems(ui.Center).Radius(9).
		Background(settingsGlassControlBg(p, false)).Border(1, p.BorderSubtle).Children(func() {
		ui.Box(c).Size(30, 30).Radius(8).Center().Shrink(0).Background(settingsGlassTrackBg(p)).Children(func() {
			ui.Icon(c, kubai.FileText()).FontSize(15).TextColor(p.IconMuted)
		})
		ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
			ui.Text(c, name).FontSize(12.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…")
			if meta != "" {
				ui.Text(c, meta).FontSize(11).FontFeatures("tnum").TextColor(statusColor).SingleLine().Ellipsis("…")
			}
			if inProgress && file.Total > 0 {
				browserProgressBar(c, p, fraction)
			}
		})
		button := func(label, command string, icon *ui.SVG) {
			s.browserIconButton(c, p, command, s.tr(label), icon, false, false,
				func() { s.browserDownloadAction(v, file, command) })
		}
		switch file.State {
		case browser.DownloadWaiting:
			nebulaSecondaryButton(c, p, "save-download", s.tr("Save as…"), kubai.Download(), 26, false,
				func() { s.browserDownloadAction(v, file, "save") })
		case browser.DownloadPending:
			button("Pause", "pause", kubai.CirclePause())
		case browser.DownloadPaused:
			button("Resume", "resume", kubai.Play())
		case browser.DownloadCompleted:
			if file.Path != "" {
				filePath := file.Path
				s.browserIconButton(c, p, "show-in-folder", s.tr("Show in folder"), kubai.FolderOpen(), false, false,
					func() { go mygo.Shell.ShowItemInFolder(filePath) })
			}
		}
		if file.State == browser.DownloadWaiting || inProgress {
			button("Cancel", "cancel", kubai.X())
		}
	})
}

type browserFullscreen struct {
	threadID                string
	tabID                   uint64
	view                    *browserView
	pageRequest, ownsWindow bool
}

func (s *desktop) enterBrowserFullscreen(threadID string, v *browserView, tabID uint64, pageRequest bool) {
	if s.browserFull.tabID != 0 || s.win == nil {
		return
	}
	ownsWindow := !s.win.IsFullScreen()
	s.browserFull = browserFullscreen{threadID, tabID, v, pageRequest, ownsWindow}
	v.findOpen, v.menuOpen, v.site.open = false, false, false
	if ownsWindow {
		s.win.SetFullScreen(true)
	}
}

func (s *desktop) leaveBrowserFullscreen(exitPage bool) {
	full := s.browserFull
	s.browserFull = browserFullscreen{}
	if full.tabID == 0 {
		return
	}
	if exitPage {
		if tab, ok := full.view.tab(full.tabID); ok && tab.Snapshot.Fullscreen {
			s.browserNativeAction(full.view, full.tabID, "exit_fullscreen", false)
		}
	}
	if full.ownsWindow && s.win != nil {
		s.win.SetFullScreen(false)
	}
}

func (s *desktop) toggleBrowserFullscreen(threadID string, v *browserView, tabID uint64) {
	if s.browserFull.tabID != 0 {
		s.leaveBrowserFullscreen(true)
		return
	}
	s.enterBrowserFullscreen(threadID, v, tabID, false)
}
