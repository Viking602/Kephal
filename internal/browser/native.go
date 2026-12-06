package browser

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

func canRememberMediaPermission(tab *TabRecord, prompt *PermissionPrompt) bool {
	if !prompt.IsMedia || prompt.Origin == "" || prompt.Origin != prompt.TopOrigin ||
		tab.Snapshot.Context.Kind == "private" || tab.Snapshot.AgentDriven || len(prompt.Kinds) == 0 {
		return false
	}
	for _, kind := range prompt.Kinds {
		if kind != PermCamera && kind != PermMicrophone {
			return false
		}
	}
	return true
}

func mediaPermissionKey(origin string, kind PermissionKind) string {
	return "media|" + origin + "|" + string(kind)
}

func (m *Manager) rememberedMediaPermission(tab *TabRecord, prompt *PermissionPrompt) bool {
	if !canRememberMediaPermission(tab, prompt) {
		return false
	}
	for _, kind := range prompt.Kinds {
		if !m.persisted.Permissions[mediaPermissionKey(prompt.Origin, kind)] {
			return false
		}
	}
	return true
}

func (m *Manager) NativeAction(ctx context.Context, tabID uint64, action string, active bool) error {
	switch action {
	case "print", "dev_tools", "exit_fullscreen", "set_muted":
	default:
		return errors.New("unknown browser command")
	}
	if err := m.wakeIfHibernated(ctx, tabID, ""); err != nil {
		return err
	}
	m.mu.RLock()
	conn, supported, tab := m.conn, m.cef, m.tabs[tabID]
	m.mu.RUnlock()
	if conn == nil || !supported || tab == nil {
		return errors.New("this browser command requires the embedded CEF engine")
	}
	return conn.Send(HostMsg{Type: action, TabID: tabID, Active: active})
}

func (m *Manager) DownloadAction(tabID uint64, rawID, action, path string) error {
	id, err := strconv.ParseUint(rawID, 10, 32)
	if err != nil {
		return err
	}
	m.mu.RLock()
	conn := m.conn
	var state DownloadState
	downloads := m.backgroundDownloads[tabID]
	if tab := m.tabs[tabID]; tab != nil {
		downloads = tab.Downloads
	}
	for _, file := range downloads {
		if file.ID == rawID {
			state = file.State
			break
		}
	}
	m.mu.RUnlock()
	if conn == nil || state == "" {
		return errors.New("browser download is no longer available")
	}
	valid := false
	switch action {
	case "save":
		valid = state == DownloadWaiting && filepath.IsAbs(path)
	case "pause":
		valid = state == DownloadPending
	case "resume":
		valid = state == DownloadPaused
	case "cancel":
		valid = state == DownloadWaiting || state == DownloadPending || state == DownloadPaused
	}
	if !valid {
		return errors.New("the download cannot accept that action")
	}
	return conn.Send(HostMsg{Type: "download_action", TabID: tabID, ID: id, Cmd: action, Path: path})
}

func (m *Manager) ContextMenuAction(ctx context.Context, tabID, id uint64, action string) error {
	switch action {
	case "dismiss", "open_link", "open_image", "inspect", "save_link", "save_image", "undo", "redo", "cut", "paste", "selectAll":
	default:
		return errors.New("unknown page menu command")
	}
	m.mu.Lock()
	conn, tab := m.conn, m.tabs[tabID]
	if conn == nil || tab == nil || tab.ContextMenu == nil || tab.ContextMenu.ID != id {
		m.mu.Unlock()
		return errors.New("the page menu has closed")
	}
	menu := *tab.ContextMenu
	opts := OpenTabOptions{
		ThreadID: tab.ThreadID, Private: tab.Snapshot.Context.Kind == "private", Transient: tab.Transient,
	}
	if err := conn.Send(HostMsg{Type: "context_menu_action", TabID: tabID, ID: id, Cmd: action}); err != nil {
		m.mu.Unlock()
		return err
	}
	tab.ContextMenu = nil
	m.mu.Unlock()
	m.notify()
	switch action {
	case "open_link":
		opts.URL = menu.Link
	case "open_image":
		opts.URL = menu.Image
	default:
		return nil
	}
	if opts.URL == "" {
		return errors.New("the page has no link for this action")
	}
	_, err := m.OpenTab(ctx, opts)
	return err
}

func (m *Manager) AnswerFilePicker(tabID, id uint64, paths []string) error {
	for _, path := range paths {
		if !filepath.IsAbs(path) {
			return errors.New("the selected path must be absolute")
		}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	conn, tab := m.conn, m.tabs[tabID]
	if conn == nil || tab == nil || tab.FilePicker == nil || tab.FilePicker.ID != id {
		return errors.New("the page file picker has closed")
	}
	return conn.Send(HostMsg{Type: "answer_file_picker", TabID: tabID, ID: id, Paths: paths})
}

func (m *Manager) SavePDF(ctx context.Context, tabID uint64, path string) error {
	if !filepath.IsAbs(path) {
		return errors.New("choose an absolute path for the PDF")
	}
	if _, ok := m.GetTab(tabID); !ok {
		return errors.New("browser tab is no longer available")
	}
	result, err := m.callCDP(ctx, tabID, "Page.printToPDF", map[string]any{
		"printBackground": true, "preferCSSPageSize": true,
	})
	if err != nil {
		return err
	}
	var pdf struct {
		Data string `json:"data"`
	}
	if err := json.Unmarshal(result, &pdf); err != nil {
		return err
	}
	if !strings.HasPrefix(pdf.Data, "JVBERi0") {
		return errors.New("the renderer did not produce a PDF")
	}
	data, err := base64.StdEncoding.DecodeString(pdf.Data)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o600)
}
