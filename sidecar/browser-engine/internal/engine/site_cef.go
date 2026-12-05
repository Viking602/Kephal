package engine

import (
	"encoding/json"
	"net/url"
	"path/filepath"
	"strconv"
	"unsafe"

	"kephal-browser-engine/internal/cef"
	"kephal-browser-engine/internal/policy"
	"kephal-browser-engine/internal/wire"
)

func (t *cefTab) sitePermissions(msg wire.HostMsg) {
	origin, _ := msg.Params["origin"].(string)
	reset, _ := msg.Params["reset"].(bool)
	reply := wire.EngineMsg{Type: "cdp_response", TabID: t.tabID, RequestID: msg.RequestID}
	if t.hostPtr != 0 && origin != "" && origin == sitePermissionOrigin(t.snap.URL) {
		reply.OK = true
		reply.Result, _ = json.Marshal(t.backend.lib.SitePermissions(t.hostPtr, origin, reset))
	} else {
		reply.Result = json.RawMessage(`{"message":"The tab has left this site"}`)
	}
	t.backend.hub.SendControl(reply)
}

type cefPermission struct {
	id, promptID uint64
	callback     uintptr
	mask         uint32
	media        bool
}

// The bit positions are defined by cef_permission_request_types_t in CEF 158.
var sitePermissionNames = [...]string{
	"augmented reality", "camera controls", "camera", "screen capture controls",
	"clipboard-read", "storage access", "disk quota", "local fonts",
	"location", "hand tracking", "identity provider", "idle detection",
	"microphone", "MIDI", "multiple downloads", "notifications",
	"keyboard lock", "pointer lock", "protected media", "protocol handler",
	"storage access", "virtual reality", "app installation", "window management",
	"file system access", "local network access", "local network access",
	"loopback network access", "sensors", "browser sign-in",
}

func sitePermissionOrigin(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || u.User != nil {
		return ""
	}
	return u.Scheme + "://" + u.Host
}

func (t *cefTab) OnPermission(origin string, mask uint32, media bool, promptID uint64, cb uintptr) bool {
	origin = sitePermissionOrigin(origin)
	if origin == "" || t.permission.callback != 0 || mask == 0 {
		return false
	}
	var kinds []string
	if media {
		// Desktop capture needs a source picker. An OSR permission decision
		// can select camera/mic permission bits, but has no source picker.
		if mask&^3 != 0 {
			return false
		}
		if mask&1 != 0 {
			kinds = append(kinds, "microphone")
		}
		if mask&2 != 0 {
			kinds = append(kinds, "camera")
		}
	} else {
		if mask>>len(sitePermissionNames) != 0 {
			return false
		}
		for bit, name := range sitePermissionNames {
			if mask&(1<<bit) != 0 {
				kinds = append(kinds, name)
			}
		}
	}
	t.nextDialogID++
	p := cefPermission{id: t.nextDialogID, promptID: promptID, callback: cb, mask: mask, media: media}
	cef.AddRef(cb)
	t.permission = p
	t.backend.hub.SendControl(wire.EngineMsg{
		Type: "permission_request", TabID: t.tabID,
		Permission: &wire.PermissionPrompt{
			ID: p.id, Origin: origin, TopOrigin: sitePermissionOrigin(t.snap.URL), Kinds: kinds, IsMedia: media,
		},
	})
	return true
}

func (t *cefTab) answerPermission(id uint64, allow, dismiss bool) {
	p := t.permission
	if p.callback == 0 || id != p.id {
		return
	}
	t.permission = cefPermission{}
	defer cef.Release(p.callback)
	if p.media {
		callback := (*cef.MediaAccessCallback)(unsafe.Pointer(p.callback))
		if allow && !dismiss {
			cef.Call2(callback.Cont, p.callback, uintptr(p.mask))
		} else {
			cef.Call1(callback.Cancel, p.callback)
		}
	} else {
		const (
			accept        = 0
			deny          = 1
			dismissPrompt = 2
		)
		result := uintptr(deny)
		if dismiss {
			result = dismissPrompt
		} else if allow {
			result = accept
		}
		callback := (*cef.PermissionPromptCallback)(unsafe.Pointer(p.callback))
		cef.Call2(callback.Cont, p.callback, result)
	}
	t.backend.hub.SendControl(wire.EngineMsg{Type: "permission_dismissed", TabID: t.tabID, ID: id})
}

func (t *cefTab) OnPermissionDismissed(promptID uint64) {
	p := t.permission
	if p.callback != 0 && !p.media && p.promptID == promptID {
		t.permission = cefPermission{}
		cef.Release(p.callback)
		t.backend.hub.SendControl(wire.EngineMsg{Type: "permission_dismissed", TabID: t.tabID, ID: p.id})
	}
}

type cefDownload struct {
	file            wire.DownloadFile
	before, control uintptr
}

func (t *cefTab) emitDownload(d *cefDownload) {
	file := d.file
	t.backend.hub.SendControl(wire.EngineMsg{Type: "download", TabID: t.tabID, File: &file})
}

func (t *cefTab) OnBeforeDownload(file cef.Download, cb uintptr) bool {
	if t.backend.downloadTabs[t.tabID] == t || t.downloads[file.ID] != nil {
		return false
	}
	if t.downloads == nil {
		t.downloads = make(map[uint32]*cefDownload)
	}
	cef.AddRef(cb)
	d := &cefDownload{before: cb, file: wire.DownloadFile{
		ID: strconv.FormatUint(uint64(file.ID), 10), TabID: t.tabID, Name: file.Name, Mime: file.MIME,
		SourceURL: file.URL, Total: uint64(max(file.Total, 0)), State: "waiting",
	}}
	t.downloads[file.ID] = d
	t.emitDownload(d)
	return true
}

func (b *CEFBackend) keepDownloadsAfterClose(tabID uint64) bool {
	t := b.tab(tabID)
	if t == nil || t.snap.Context.Kind == "private" {
		return false
	}
	// The user chose a destination for every download retained here. Cancel
	// prompts waiting for a choice and keep Chromium's download owner alive.
	for id, item := range t.downloads {
		if item.before != 0 {
			t.downloadAction(id, "cancel", "")
		}
	}
	if len(t.downloads) == 0 {
		return false
	}
	b.mu.Lock()
	delete(b.tabs, tabID)
	delete(b.visibleTabs, tabID)
	delete(b.unthrottledTabs, tabID)
	if b.focusedTab == tabID {
		b.focusedTab = 0
	}
	b.downloadTabs[tabID] = t
	b.mu.Unlock()
	t.keepAlive = false
	t.setFocus(false)
	t.setAwake(false)
	t.answerPermission(t.permission.id, false, true)
	if t.hostPtr != 0 {
		host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
		cef.Call2(host.SetAudioMuted, t.hostPtr, 1)
	}
	t.answerFilePicker(t.filePicker.id, nil)
	// Closing the tab stops its page activity. DownloadItem I/O lives in
	// Chromium's browser process and continues while the page is frozen.
	b.sendInternalCDP(t, "Page.setWebLifecycleState", map[string]any{"state": "frozen"})
	b.hub.SendControl(wire.EngineMsg{Type: "tab_closed", TabID: tabID})
	return true
}

func (t *cefTab) OnDownloadUpdated(file cef.Download, cb uintptr) {
	d := t.downloads[file.ID]
	if d == nil {
		return
	}
	prev := d.file
	d.file.Bytes = uint64(max(file.Received, 0))
	d.file.Total = uint64(max(file.Total, 0))
	switch {
	case file.Complete:
		d.file.State, d.file.Path = "completed", file.Path
	case file.Canceled:
		d.file.State = "canceled"
	case file.Interrupted:
		d.file.State = "failed"
	case file.Paused:
		d.file.State = "paused"
	case d.before == 0:
		d.file.State = "pending"
	}
	terminal := file.Complete || file.Canceled || file.Interrupted
	if cb != d.control || terminal {
		cef.Release(d.control)
		d.control = 0
		if !terminal && cb != 0 {
			cef.AddRef(cb)
			d.control = cb
		}
	}
	if terminal {
		delete(t.downloads, file.ID)
		cef.Release(d.before)
	}
	if d.file != prev {
		t.emitDownload(d)
	}
}

func (t *cefTab) downloadAction(id uint32, action, path string) {
	d := t.downloads[id]
	if d == nil {
		return
	}
	if d.before != 0 {
		cb := d.before
		switch action {
		case "save":
			if !filepath.IsAbs(path) {
				return
			}
			d.before, d.file.State = 0, "pending"
			t.emitDownload(d)
			name := t.backend.lib.ToCEFString(path)
			cef.Call3((*cef.BeforeDownloadCallback)(unsafe.Pointer(cb)).Cont, cb, uintptr(unsafe.Pointer(&name)), 0)
			t.backend.lib.ClearCEFString(&name)
		case "cancel":
			delete(t.downloads, id)
			d.before, d.file.State = 0, "canceled"
			t.emitDownload(d)
			cef.Release(d.control)
		default:
			return
		}
		cef.Release(cb)
		return
	}
	if cb := d.control; cb != 0 {
		callback := (*cef.DownloadItemCallback)(unsafe.Pointer(cb))
		cef.AddRef(cb)
		defer cef.Release(cb)
		switch action {
		case "cancel":
			cef.Call1(callback.Cancel, cb)
		case "pause":
			cef.Call1(callback.Pause, cb)
		case "resume":
			cef.Call1(callback.Resume, cb)
		}
	}
}

func (t *cefTab) closeSiteFeatures() {
	t.answerPermission(t.permission.id, false, true)
	t.answerFilePicker(t.filePicker.id, nil)
	for id, d := range t.downloads {
		delete(t.downloads, id)
		cef.Release(d.before)
		if cb := d.control; cb != 0 {
			if d.before == 0 {
				cef.Call1((*cef.DownloadItemCallback)(unsafe.Pointer(cb)).Cancel, cb)
			}
			cef.Release(cb)
		}
		d.file.State = "canceled"
		t.emitDownload(d)
	}
}

type cefFilePicker struct {
	id       uint64
	cb       uintptr
	multiple bool
}

func (t *cefTab) OnFileDialog(mode int32, name string, filters []string, callback uintptr) bool {
	modes := [...]string{"open", "multiple", "folder", "save"}
	if mode < 0 || int(mode) >= len(modes) {
		return false
	}
	cef.AddRef(callback)
	t.nextDialogID++
	id := t.nextDialogID
	if t.backend.downloadTabs[t.tabID] == t || t.filePicker.cb != 0 {
		t.backend.lib.CompleteFileDialog(callback, nil)
		cef.Release(callback)
		return true
	}
	t.filePicker = cefFilePicker{id: id, cb: callback, multiple: modes[mode] == "multiple"}
	t.backend.hub.SendControl(wire.EngineMsg{
		Type: "file_picker", TabID: t.tabID,
		FilePicker: &wire.PageFilePicker{ID: id, Mode: modes[mode], Name: filepath.Base(name), Accept: filters},
	})
	return true
}

func (t *cefTab) answerFilePicker(id uint64, paths []string) {
	picker := t.filePicker
	if picker.cb == 0 || id != picker.id {
		return
	}
	t.filePicker = cefFilePicker{}
	defer cef.Release(picker.cb)
	if len(paths) > 1 && !picker.multiple {
		paths = nil
	}
	for _, path := range paths {
		if !filepath.IsAbs(path) {
			paths = nil
			break
		}
	}
	t.backend.lib.CompleteFileDialog(picker.cb, paths)
	t.backend.hub.SendControl(wire.EngineMsg{Type: "file_picker_closed", TabID: t.tabID, ID: id})
}

func (t *cefTab) OnFullscreen(fullscreen bool) {
	t.backend.mu.Lock()
	t.snap.Fullscreen = fullscreen
	snapshot := t.snap
	t.backend.mu.Unlock()
	t.backend.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapshot})
}

func (t *cefTab) OnContextMenu(menu cef.ContextMenu) {
	t.nextDialogID++
	t.contextMenu = wire.PageContextMenu{
		ID: t.nextDialogID, X: menu.X, Y: menu.Y,
		Link: menu.Link, Image: menu.Image, Text: truncateMenuSelection(menu.Text), Edit: menu.Editable,
		EditFlags: menu.EditFlags,
	}
	snapshot := t.contextMenu
	t.backend.hub.SendControl(wire.EngineMsg{Type: "context_menu", TabID: t.tabID, ContextMenu: &snapshot})
}

func truncateMenuSelection(text string) string {
	const maxBytes = 64 * 1024
	if len(text) <= maxBytes {
		return text
	}
	for i := maxBytes; i > 0; i-- {
		if text[i]&0xc0 != 0x80 {
			return text[:i]
		}
	}
	return ""
}

func (t *cefTab) contextMenuAction(id uint64, action string) {
	menu := t.contextMenu
	if id != menu.ID || id == 0 || t.hostPtr == 0 {
		return
	}
	t.contextMenu = wire.PageContextMenu{}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	switch action {
	case "inspect":
		pt := cef.Point{X: menu.X, Y: menu.Y}
		cef.Call5(host.ShowDevTools, t.hostPtr, 0, 0, 0, uintptr(unsafe.Pointer(&pt)))
	case "save_link", "save_image":
		raw := menu.Link
		if action == "save_image" {
			raw = menu.Image
		}
		if sitePermissionOrigin(raw) == "" || !policy.IsNavigationAllowed(raw) {
			return
		}
		str := t.backend.lib.ToCEFString(raw)
		cef.Call2(host.StartDownload, t.hostPtr, uintptr(unsafe.Pointer(&str)))
		t.backend.lib.ClearCEFString(&str)
	case "undo", "redo", "cut", "paste", "selectAll":
		if menu.Edit {
			t.editCmd(action)
		}
	}
}

func (t *cefTab) nativeAction(action string, active bool) {
	if t.hostPtr == 0 {
		return
	}
	h := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	switch action {
	case "print":
		cef.Call1(h.Print, t.hostPtr)
	case "dev_tools":
		cef.Call5(h.ShowDevTools, t.hostPtr, 0, 0, 0, 0)
	case "exit_fullscreen":
		cef.Call2(h.ExitFullscreen, t.hostPtr, 0)
	case "set_muted":
		var flag uintptr
		if active {
			flag = 1
		}
		cef.Call2(h.SetAudioMuted, t.hostPtr, flag)
		t.backend.mu.Lock()
		t.snap.Muted = active
		snapshot := t.snap
		t.backend.mu.Unlock()
		t.backend.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapshot})
	}
}
