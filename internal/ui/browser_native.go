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
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func (s *desktop) openChrome(v *browserView, urls []string, private bool) {
	go func() {
		if err := browser.OpenChrome(urls, private); err != nil {
			s.postBrowser(v, func() {
				v.issue = err.Error()
				v.bump()
			})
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
			s.postBrowser(v, func() {
				v.issue = err.Error()
				v.bump()
			})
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
			s.postBrowser(v, func() {
				v.issue = err.Error()
				v.bump()
			})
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
			s.postBrowser(v, func() {
				v.issue = err.Error()
				v.bump()
			})
		}
	}()
}

func (s *desktop) browserAnswerFilePicker(v *browserView, tabID uint64, request browser.PageFilePicker, choose bool) {
	if v.filePickerBusy || !s.connected || s.ctx == nil {
		return
	}
	v.filePickerBusy = true
	v.bump()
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
			v.bump()
		})
	}()
}

func (s *desktop) browserFilePickerBar(v *browserView, tab browser.TabRecord) {
	request := *tab.FilePicker
	tabID := tab.Snapshot.TabID
	label, note := "Choose files", "Page file chooser"
	if request.Mode == "folder" {
		label, note = "Open in Google Chrome", "Upload folder"
	} else if request.Mode == "save" {
		label = "Save as…"
	}
	browserNoticeRow(s.pal, "browser-file-picker", s.trSig(note), kubai.Paperclip(), false, func() {
		nebulaSecondaryButton(s.pal, "browser-file-picker-cancel", s.trSig("Cancel"), nil, 26, func() bool {
			_ = v.rxInit().rev.Get()
			return v.filePickerBusy
		}, func() { s.browserAnswerFilePicker(v, tabID, request, false) })
		nebulaGradientButton(s.pal, "browser-file-picker-choose", s.trSig(label), nil, 26, func() bool {
			_ = v.rxInit().rev.Get()
			return v.filePickerBusy || isAgentPromptGuarded(tab)
		}, func() {
			if request.Mode == "folder" {
				s.openChrome(v, []string{tab.Snapshot.URL}, tab.Snapshot.Context.Kind == "private")
				s.browserAnswerFilePicker(v, tabID, request, false)
			} else {
				s.browserAnswerFilePicker(v, tabID, request, true)
			}
		})
	})
}

func (s *desktop) browserDownloadRow(v *browserView, file browser.DownloadFile) {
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
	failed := file.State == browser.DownloadFailed
	switch file.State {
	case browser.DownloadPaused:
		if meta == "" {
			meta = s.tr("Paused")
		} else {
			meta = s.tr("Paused") + " · " + meta
		}
	case browser.DownloadFailed:
		meta = s.tr("Download failed")
	case browser.DownloadCanceled:
		meta = s.tr("Canceled")
	}
	ui.Row().Key(fmt.Sprintf("browser-download-%d-%s-%s", file.TabID, file.ID, file.Path)).Style(
		style.Width(style.Fill),
		style.MinWidth(0),
		style.Padding(8),
		style.Gap(9),
		style.Align(style.Center),
		style.Radius(9),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			return style.Of(
				style.Background(settingsGlassControlBg(p, false)),
				style.BorderColor(p.BorderSubtle),
			)
		}),
	).Children(func() {
		ui.Box().Style(
			style.Width(30),
			style.Height(30),
			style.Radius(8),
			style.Align(style.Center),
			style.Justify(style.Center),
			style.NoShrink(true),
			style.Background(func() style.Color { return settingsGlassTrackBg(s.pal()) }),
		).Children(func() {
			ui.Icon(kubai.FileText()).Style(
				style.FontSize(15),
				style.TextColor(func() style.Color { return s.pal().IconMuted }),
			)
		})
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
			ui.Text(name).Style(
				style.FontSize(12.5),
				style.FontWeight(560),
				style.TextColor(func() style.Color { return s.pal().Text }),
				style.SingleLine(true),
				style.Ellipsis("…"),
			)
			if meta != "" {
				ui.Text(meta).Style(
					style.FontSize(11),
					style.FontFeatures("tnum"),
					style.TextColor(func() style.Color {
						p := s.pal()
						if failed {
							return p.Danger
						}
						return p.TextMuted
					}),
					style.SingleLine(true),
					style.Ellipsis("…"),
				)
			}
			if inProgress && file.Total > 0 {
				frac := fraction
				browserProgressBar(s.pal, func() float32 { return frac })
			}
		})
		button := func(label, command string, icon *ui.SVG) {
			s.browserIconButton(command, s.trSig(label), icon, nil, nil,
				func() { s.browserDownloadAction(v, file, command) })
		}
		switch file.State {
		case browser.DownloadWaiting:
			nebulaSecondaryButton(s.pal, "save-download", s.trSig("Save as…"), kubai.Download(), 26, false,
				func() { s.browserDownloadAction(v, file, "save") })
		case browser.DownloadPending:
			button("Pause", "pause", kubai.CirclePause())
		case browser.DownloadPaused:
			button("Resume", "resume", kubai.Play())
		case browser.DownloadCompleted:
			if file.Path != "" {
				filePath := file.Path
				s.browserIconButton("show-in-folder", s.trSig("Show in folder"), kubai.FolderOpen(), nil, nil,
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
	s.setBrowserFullTabID(tabID)
	v.setFindOpen(false)
	v.setMenuOpen(false)
	v.setSiteOpen(false)
	s.bumpBrowserView(threadID, v)
	if ownsWindow {
		s.win.SetFullScreen(true)
	}
}

func (s *desktop) leaveBrowserFullscreen(exitPage bool) {
	full := s.browserFull
	s.browserFull = browserFullscreen{}
	s.setBrowserFullTabID(0)
	if full.tabID == 0 {
		return
	}
	if full.view != nil {
		s.bumpBrowserView(full.threadID, full.view)
	}
	if exitPage && full.view != nil {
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
