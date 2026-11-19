package ui

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
	"akivli/internal/ipc"
	agent "akivli/internal/runtime"
	"akivli/internal/workspace"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
)

type prefs struct {
	LayoutVersion                int
	Thread, Language, Appearance string
	Theme                        string
	Sidebar, Main, TerminalSplit float32
	SidebarHidden                bool
	ShowWorkspace, ShowChecks    bool
	DiffSplit                    bool
	BottomTab                    int
	Settled                      map[string]bool
	SettledCollapsed             bool
	LastRuntime, LastModel       string
}

func clonePrefs(p prefs) prefs {
	p.Settled = maps.Clone(p.Settled)
	return p
}

func prefsEqual(a, b prefs) bool {
	return a.LayoutVersion == b.LayoutVersion &&
		a.Thread == b.Thread &&
		a.Language == b.Language &&
		a.Appearance == b.Appearance &&
		a.Theme == b.Theme &&
		a.Sidebar == b.Sidebar &&
		a.Main == b.Main &&
		a.TerminalSplit == b.TerminalSplit &&
		a.SidebarHidden == b.SidebarHidden &&
		a.ShowWorkspace == b.ShowWorkspace &&
		a.ShowChecks == b.ShowChecks &&
		a.DiffSplit == b.DiffSplit &&
		a.BottomTab == b.BottomTab &&
		a.SettledCollapsed == b.SettledCollapsed &&
		a.LastRuntime == b.LastRuntime &&
		a.LastModel == b.LastModel &&
		maps.Equal(a.Settled, b.Settled)
}

type sessionView struct {
	draft, savedDraft string
	loadedDraft       bool
	editingDraft      bool
	sending           bool
	list              ui.ListState
	timelineCount     int
	history           []domain.Entry
	older             bool
	paged             bool
	fetching          bool
	expanded          map[string]bool
	queueCollapsed    bool
	editingQueueID    string
	editingQueueDraft string
}

func shortcut(key string) string {
	if ui.Cmd == ui.Super {
		return "⌘" + key
	}
	return "Ctrl+" + key
}

type panelView struct {
	dir                                        string
	files                                      []workspace.FileNode
	changes                                    []workspace.Change
	file                                       workspace.File
	edit                                       *editor.State
	diff                                       *editor.DiffState
	diffPath, issue                            string
	check                                      string
	busy                                       bool
	loaded, saving, listingChanges, binaryDiff bool
	fileList, changeList                       ui.ListState
	requestFile                                string
	terminal                                   *terminal.Terminal
	terminalThemeKey                           string
	attachment, terminalIssue                  string
	terminalBusy                               bool
	browser                                    browserView
}

type desktop struct {
	ctx          context.Context
	client       ipc.Client
	ensure       func(context.Context) error
	win          *mygo.Window
	target       atomic.Value
	changes      chan struct{}
	writes       chan func(context.Context)
	connected    bool
	starting     bool
	shuttingDown bool
	snapshot     domain.Snapshot
	selected     string
	project      string
	sessions     map[string]*sessionView
	panels       map[string]*panelView
	prefs        prefs
	lastPrefs    prefs
	draftTimer   *time.Timer
	notice       string
	needsConfirm bool
	confirmLabel string
	confirm      func()
	settings         bool
	settingsTab      int
	settingsRuntime  string
	runtimeSettings  domain.RuntimeSettings
	settingsDraft    domain.RuntimeSettings
	settingsEnvText  map[string]string
	settingsEnvOpen  bool
	settingsLoaded   bool
	settingsSaving   bool
	settingsSaved    bool
	settingsErr      string
	settingsDataDir  string
	paletteOpen      bool
	paletteQuery     string
	paletteIndex     int
	paletteFocus     bool
	picker           projectPickerState
	composingNew         bool
	newDraft             string
	newDraftFocus        bool
	newSending           bool
	newModel             string
	newRuntime           string
	newEffort            domain.EffortLevel
	newServiceTier       domain.ServiceTier
	newModelPopOpen      bool
	newEffortPopOpen     bool
	newSpeedPopOpen      bool
	newProjectMenuOpen   bool
	modelPopOpen         bool
	effortPopOpen        bool
	speedPopOpen         bool
	settingsModelPopOpen bool
	customModelDraft     string
	modeMenuOpen         bool
	handoff      handoffView
	review       domain.Review
	reviewOpen   bool
	page         int
	narrowPage   int
	search           string
	searchFocus      bool
	filterMenuOpen   bool
	filterProject    string
	filterActiveOnly bool
	collapsed        map[string]bool
	probes               map[string]agent.Info
	probing              bool
	installJobs          map[string]app.InstallJob
	installOptions       map[string][]app.InstallOption
	installPolling       bool
	installMethodMenu    bool
}

func Run(client ipc.Client, ensure func(context.Context) error) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &desktop{
		ctx:             ctx,
		client:          client,
		ensure:          ensure,
		changes:         make(chan struct{}, 1),
		writes:          make(chan func(context.Context), 128),
		starting:        true,
		sessions:        make(map[string]*sessionView),
		panels:          make(map[string]*panelView),
		collapsed:       make(map[string]bool),
		settingsRuntime: "codex",
		runtimeSettings: domain.DefaultRuntimeSettings(),
		settingsDraft:   domain.DefaultRuntimeSettings(),
		settingsEnvText: make(map[string]string),
		settingsDataDir: client.DataDir,
	}
	s.prefs = prefs{
		Language:      "zh-Hans",
		Appearance:    "dark",
		Theme:         "t3-code",
		Sidebar:       264,
		Main:          62,
		TerminalSplit: 70,
		BottomTab:     1,
	}
	if b, err := os.ReadFile(filepath.Join(client.DataDir, "layout.json")); err == nil {
		_ = json.Unmarshal(b, &s.prefs)
	}
	if s.prefs.LayoutVersion < 2 {
		s.prefs.LayoutVersion = 2
		s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	}
	if s.prefs.Theme == "" {
		s.prefs.Theme = "t3-code"
	}
	if s.prefs.TerminalSplit == 0 {
		s.prefs.TerminalSplit = 70
	}
	s.prefs.Sidebar = max(200, min(360, s.prefs.Sidebar))
	s.prefs.Main = max(42, min(78, s.prefs.Main))
	s.prefs.TerminalSplit = max(40, min(84, s.prefs.TerminalSplit))
	if s.prefs.Settled == nil {
		s.prefs.Settled = make(map[string]bool)
	}
	s.lastPrefs = clonePrefs(s.prefs)
	s.selected = s.prefs.Thread
	s.target.Store(s.selected)
	mygo.App.WhenReady(func() {
		s.win = mygo.NewWindow(mygo.WindowOptions{
			Title:           "akivli",
			Width:           1420,
			Height:          900,
			MinWidth:        700,
			MinHeight:       540,
			TitleBarStyle:   mygo.TitleBarHiddenInset,
			TitleBarHeight:  44,
			BackgroundColor: "light-dark(#ffffff, #0c0c0f)",
			Content:         ui.View(s.view),
		})
		s.win.OnClosed(func() { mygo.App.Quit() })
		go s.writeLoop()
		go s.watch()
	})
	err := mygo.App.Run()
	s.close()
	return err
}

func (s *desktop) close() {
	if s.draftTimer != nil {
		s.draftTimer.Stop()
	}
	if s.shuttingDown {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	drafts := make(map[string]string)
	for id, session := range s.sessions {
		if session.editingDraft && !session.sending {
			drafts[id] = session.draft
		}
	}
	p := clonePrefs(s.prefs)
	done := make(chan struct{})
	select {
	case s.writes <- func(context.Context) {
		defer close(done)
		_ = writePrefs(s.client.DataDir, p)
		for id, text := range drafts {
			_ = s.client.Call(ctx, "draft.save", domain.ID(), app.TextParams{ThreadID: id, Text: text}, nil)
		}
	}:
	case <-ctx.Done():
		return
	}
	select {
	case <-done:
	case <-ctx.Done():
	}
}

func (s *desktop) writeLoop() {
	for {
		select {
		case <-s.ctx.Done():
			return
		case call := <-s.writes:
			call(s.ctx)
		}
	}
}

func (s *desktop) queue(call func(context.Context)) {
	if s.writes == nil {
		return
	}
	select {
	case s.writes <- call:
	default:
		s.notice = s.tr("Too many pending actions. Try again shortly.")
	}
}

func (s *desktop) post(fn func()) {
	if s.ctx != nil && s.ctx.Err() == nil && s.win != nil {
		s.win.Update(fn)
	}
}

func (s *desktop) wake() {
	if s.changes == nil {
		return
	}
	select {
	case s.changes <- struct{}{}:
	default:
	}
}

func (s *desktop) watch() {
	attached := false
	for s.ctx.Err() == nil {
		if !attached {
			err := s.ensure(s.ctx)
			if err != nil {
				s.post(func() { s.starting, s.connected, s.notice = false, false, err.Error() })
				if !s.wait(2 * time.Second) {
					return
				}
				continue
			}
			attached = true
			s.post(func() {
				s.starting, s.connected, s.notice = false, true, ""
				s.loadSettings()
				s.loadInstallStatus()
				s.probe()
			})
		}
		id := s.target.Load().(string)
		var snap domain.Snapshot
		if err := s.client.Call(s.ctx, "snapshot", "", app.ThreadParams{ThreadID: id}, &snap); err != nil {
			attached = false
			s.post(func() { s.connected, s.notice = false, err.Error() })
			continue
		}
		s.post(func() { s.useSnapshot(id, snap) })
		if !s.follow(id, snap.CutoffSeq) {
			attached = false
		}
	}
}

func (s *desktop) follow(id string, seq int64) bool {
	for s.target.Load().(string) == id && s.ctx.Err() == nil {
		select {
		case <-s.changes:
			return true
		default:
		}
		var events []domain.Event
		ctx, cancel := context.WithTimeout(s.ctx, 2*time.Second)
		err := s.client.Call(ctx, "events", "", app.EventsParams{After: seq, WaitMillis: 850}, &events)
		cancel()
		if err != nil {
			s.post(func() { s.connected, s.notice = false, err.Error() })
			return false
		}
		for _, e := range events {
			if e.ThreadID == id && (e.Kind == "RunFinished" || e.Kind == "FileSaved") {
				s.post(func() {
					if s.selected == id && s.page == 1 {
						s.loadChanges(false)
					}
				})
			}
		}
		if len(events) > 0 {
			_ = s.wait(30 * time.Millisecond)
			return true
		}
	}
	return true
}

func (s *desktop) wait(d time.Duration) bool {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-s.ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

func (s *desktop) useSnapshot(id string, snap domain.Snapshot) {
	if id != s.selected {
		return
	}
	s.snapshot = snap
	if s.project == "" && len(snap.Projects) > 0 {
		s.project = snap.Projects[0].ID
	}
	if id == "" && len(snap.Threads) > 0 {
		s.selectThread(snap.Threads[0])
		return
	}
	if t, ok := s.current(); ok {
		if s.project == "" {
			s.project = t.ProjectID
		}
		view := s.session(t.ID)
		if !view.loadedDraft {
			view.savedDraft, view.loadedDraft = t.Draft, true
			if !view.editingDraft {
				view.draft = t.Draft
			}
			s.refreshPanel()
			if s.prefs.BottomTab == 1 {
				s.tryAttachTerminal(t.ID)
			}
		}
		view.merge(snap.Timeline, snap.HasOlder)
	}
}

func (s *desktop) session(id string) *sessionView {
	if s.sessions == nil {
		s.sessions = make(map[string]*sessionView)
	}
	if s.sessions[id] == nil {
		s.sessions[id] = &sessionView{expanded: make(map[string]bool)}
	}
	return s.sessions[id]
}

func (s *desktop) panel(id string) *panelView {
	if s.panels == nil {
		s.panels = make(map[string]*panelView)
	}
	if s.panels[id] == nil {
		s.panels[id] = &panelView{dir: "."}
	}
	return s.panels[id]
}

func (s *desktop) current() (domain.Thread, bool) {
	for _, t := range s.snapshot.Threads {
		if t.ID == s.selected {
			return t, true
		}
	}
	return domain.Thread{}, false
}

func (s *desktop) selectThread(t domain.Thread) {
	if s.collapsed == nil {
		s.collapsed = make(map[string]bool)
	}
	s.collapsed[t.ProjectID] = false
	s.composingNew = false
	s.settings = false
	if t.ID == s.selected {
		return
	}
	s.flushDraft(s.selected)
	s.selected, s.project, s.prefs.Thread = t.ID, t.ProjectID, t.ID
	s.snapshot.Approvals = nil
	s.target.Store(t.ID)
	s.notice = ""
	s.wake()
	s.refreshPanel()
}

func (s *desktop) call(method string, args, result any, after func(error)) {
	id := domain.ID()
	s.queue(func(ctx context.Context) {
		err := s.client.Call(ctx, method, id, args, result)
		var remote *ipc.Error
		if err != nil && !errors.As(err, &remote) && ctx.Err() == nil {
			err = s.client.Call(ctx, method, id, args, result)
		}
		s.post(func() {
			if err != nil {
				s.notice = err.Error()
			}
			if after != nil {
				after(err)
			}
			s.wake()
		})
	})
}

func (s *desktop) changeDraft(id string) {
	v := s.session(id)
	v.editingDraft = true
	if s.draftTimer != nil {
		s.draftTimer.Stop()
	}
	s.draftTimer = time.AfterFunc(300*time.Millisecond, func() { s.post(func() { s.flushDraft(id) }) })
}

func (s *desktop) flushDraft(id string) {
	v := s.sessions[id]
	if v == nil || !v.editingDraft || v.sending || v.draft == v.savedDraft {
		return
	}
	text := v.draft
	s.call("draft.save", app.TextParams{ThreadID: id, Text: text}, nil, func(err error) {
		if err == nil {
			v.savedDraft = text
			v.editingDraft = v.draft != text
		}
	})
}

func (s *desktop) send(id string) {
	s.sendDraft(id, "run.send", "")
}

func (s *desktop) steer(id, run string) {
	s.sendDraft(id, "run.steer", run)
}

func (s *desktop) sendDraft(id, method, run string) {
	v := s.session(id)
	if strings.TrimSpace(v.draft) == "" || v.sending {
		return
	}
	s.setSettled(id, false)
	text := v.draft
	if s.writes == nil {
		// Headless/demo mode: simulate queue or mid-turn steer locally.
		if method == "run.steer" {
			seq := int64(len(v.history) + 1)
			v.history = append(v.history, domain.Entry{
				Seq: seq, ID: run + "/steer-" + domain.ID()[:8], RunID: run,
				Kind: "steer", Text: text, Status: "acknowledged",
			})
		} else {
			newRun := domain.Run{
				ID: "run-q-" + domain.ID()[:8], ThreadID: id, Kind: "agent",
				State: domain.Queued, Input: text, CreatedAt: time.Now().UTC(),
			}
			s.snapshot.Runs = append([]domain.Run{newRun}, s.snapshot.Runs...)
		}
		v.draft, v.savedDraft, v.editingDraft = "", "", false
		v.list.ScrollToEnd()
		return
	}
	s.flushDraft(id)
	v.sending = true
	var input any = app.TextParams{ThreadID: id, Text: text}
	if method == "run.steer" {
		input = app.SteerParams{RunID: run, Text: text}
	}
	s.call(method, input, nil, func(err error) {
		v.sending = false
		if err == nil {
			v.savedDraft = ""
			if text == v.draft {
				v.draft = ""
			}
			v.editingDraft = v.draft != ""
			v.list.ScrollToEnd()
		}
		s.flushDraft(id)
	})
}

// queuedAgentRuns returns pending user messages for threadID in FIFO send order
// (oldest queued first, newest at the bottom — matching the conversation flow).
func (s *desktop) queuedAgentRuns(threadID string) []domain.Run {
	var out []domain.Run
	for i := len(s.snapshot.Runs) - 1; i >= 0; i-- {
		r := s.snapshot.Runs[i]
		if r.ThreadID == threadID && r.Kind == "agent" && r.TaskID == "" && r.State == domain.Queued {
			out = append(out, r)
		}
	}
	return out
}

func (s *desktop) startEditQueued(v *sessionView, r domain.Run) {
	v.editingQueueID = r.ID
	v.editingQueueDraft = r.Input
}

func (s *desktop) cancelEditQueued(v *sessionView) {
	v.editingQueueID = ""
	v.editingQueueDraft = ""
}

func (s *desktop) saveEditQueued(v *sessionView) {
	runID := v.editingQueueID
	text := v.editingQueueDraft
	if runID == "" || strings.TrimSpace(text) == "" || len(text) > app.MaxInput {
		return
	}
	for i := range s.snapshot.Runs {
		if s.snapshot.Runs[i].ID == runID && s.snapshot.Runs[i].State == domain.Queued {
			s.snapshot.Runs[i].Input = text
			break
		}
	}
	v.editingQueueID = ""
	v.editingQueueDraft = ""
	if s.writes == nil {
		return
	}
	s.call("run.edit", app.EditRunParams{RunID: runID, Text: text}, nil, nil)
}

func (s *desktop) promoteQueued(t domain.Thread, r domain.Run) {
	v := s.session(t.ID)
	if v.editingQueueID == r.ID {
		s.cancelEditQueued(v)
	}
	if s.writes == nil {
		// Headless/demo mode: simulate Codex live steer promotion or queue front promotion.
		if active, ok := s.active(t.ID); ok && active.State == domain.Running && t.Runtime == "codex" && active.Kind == "agent" && t.TaskID == "" {
			for i := range s.snapshot.Runs {
				if s.snapshot.Runs[i].ID == r.ID {
					s.snapshot.Runs[i].State = domain.Cancelled
					break
				}
			}
			seq := int64(len(v.history) + 1)
			v.history = append(v.history, domain.Entry{
				Seq: seq, ID: active.ID + "/steer-" + r.ID, RunID: active.ID,
				Kind: "steer", Text: r.Input, Status: "acknowledged",
			})
			v.list.ScrollToEnd()
			return
		}
		// Move to end of s.snapshot.Runs (oldest/first in FIFO order)
		idx := -1
		for i := range s.snapshot.Runs {
			if s.snapshot.Runs[i].ID == r.ID {
				idx = i
				break
			}
		}
		if idx >= 0 {
			item := s.snapshot.Runs[idx]
			s.snapshot.Runs = append(s.snapshot.Runs[:idx], s.snapshot.Runs[idx+1:]...)
			s.snapshot.Runs = append(s.snapshot.Runs, item)
		}
		return
	}
	s.call("run.promote", app.RunParams{RunID: r.ID}, nil, nil)
}

func (s *desktop) cancelQueued(t domain.Thread, r domain.Run) {
	v := s.session(t.ID)
	if v.editingQueueID == r.ID {
		s.cancelEditQueued(v)
	}
	for i := range s.snapshot.Runs {
		if s.snapshot.Runs[i].ID == r.ID && s.snapshot.Runs[i].State == domain.Queued {
			s.snapshot.Runs[i].State = domain.Cancelled
			break
		}
	}
	if s.writes == nil {
		return
	}
	s.call("run.cancel", app.RunParams{RunID: r.ID}, nil, nil)
}

func (s *desktop) pickProject() {
	s.openProjectPicker()
}

func (s *desktop) openNewFor(projectID string) {
	if projectID != "" {
		s.project = projectID
	}
	s.openNew()
}

func (s *desktop) openNew() {
	s.ensureSettingsInit()
	s.settings = false
	s.composingNew = true
	s.newDraftFocus = true
	s.newModelPopOpen = false
	s.newEffortPopOpen = false
	s.newProjectMenuOpen = false
	s.narrowPage = 1

	if s.project == "" && len(s.snapshot.Projects) > 0 {
		s.project = s.snapshot.Projects[0].ID
	}

	// Remember last-used available runtime + model just like T3 Code
	chosenRT := ""
	if s.prefs.LastRuntime != "" && s.probes[s.prefs.LastRuntime].Available {
		chosenRT = s.prefs.LastRuntime
	}
	if chosenRT == "" {
		for _, name := range s.availableRuntimes() {
			chosenRT = name
			break
		}
	}
	if chosenRT == "" {
		chosenRT = "codex"
	}
	s.newRuntime = chosenRT
	cfg := s.runtimeSettings.ConfigFor(chosenRT)
	if s.prefs.LastRuntime == chosenRT && s.prefs.LastModel != "" {
		s.newModel = s.prefs.LastModel
	} else if cfg.Model != "" {
		s.newModel = cfg.Model
	} else if models := domain.KnownModels(chosenRT); len(models) > 0 {
		s.newModel = models[0]
	} else {
		s.newModel = ""
	}
	s.newEffort = cfg.Effort
	if chosenRT == "codex" {
		s.newServiceTier = domain.EffectiveServiceTier("", cfg.ServiceTier)
	} else {
		s.newServiceTier = domain.TierDefault
	}
}

func (s *desktop) selectNewModel(rt, model string) {
	s.ensureSettingsInit()
	prevRT := s.newRuntime
	s.newRuntime = rt
	s.newModel = strings.TrimSpace(model)
	s.prefs.LastRuntime = rt
	s.prefs.LastModel = s.newModel
	if prevRT != rt {
		s.newEffort = s.runtimeSettings.ConfigFor(rt).Effort
		if rt == "codex" {
			s.newServiceTier = domain.EffectiveServiceTier("", s.runtimeSettings.ConfigFor(rt).ServiceTier)
		} else {
			s.newServiceTier = domain.TierDefault
		}
	}
}

func (s *desktop) openPalette() {
	s.paletteOpen = true
	s.paletteQuery = ""
	s.paletteIndex = 0
	s.paletteFocus = true
}

func (s *desktop) toggleTerminal(t domain.Thread) {
	if s.prefs.ShowChecks && s.prefs.BottomTab == 1 {
		s.prefs.ShowChecks = false
		return
	}
	s.prefs.ShowChecks = true
	s.prefs.BottomTab = 1
	if t.ID != "" {
		s.tryAttachTerminal(t.ID)
	}
}

func (s *desktop) openWorkspaceTab(page int) {
	if s.prefs.ShowWorkspace && s.page == page {
		s.prefs.ShowWorkspace = false
		return
	}
	s.prefs.ShowWorkspace = true
	s.page = page
	s.refreshPanel()
}

func (s *desktop) availableRuntimes() []string {
	out := []string{}
	for _, name := range []string{"codex", "claude", "agy"} {
		if s.probes[name].Available {
			out = append(out, name)
		}
	}
	return out
}

func runtimeName(id string) string {
	switch id {
	case "codex":
		return "Codex"
	case "claude":
		return "Claude Code"
	case "agy":
		return "AGY"
	default:
		return id
	}
}

func deriveSessionTitle(prompt, fallback string) string {
	for _, raw := range strings.Split(strings.ReplaceAll(prompt, "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(raw)
		line = strings.TrimLeft(line, "#-*•> ")
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		runes := []rune(line)
		if len(runes) > 36 {
			return string(runes[:36]) + "…"
		}
		return line
	}
	return fallback
}

func (s *desktop) sendNewSession() {
	text := strings.TrimSpace(s.newDraft)
	if s.project == "" || text == "" || len(s.newDraft) > app.MaxInput || s.newSending {
		return
	}
	if len(s.availableRuntimes()) == 0 {
		s.notice = s.tr("Detect an available CLI in Settings.")
		return
	}
	s.ensureSettingsInit()
	rt := s.newRuntime
	if rt == "" || !s.probes[rt].Available {
		avail := s.availableRuntimes()
		rt = avail[0]
	}
	cfg := s.runtimeSettings.ConfigFor(rt)
	proj := s.projectFor(s.project)
	title := deriveSessionTitle(text, proj.Name)
	rawText := s.newDraft

	s.prefs.LastRuntime = rt
	s.prefs.LastModel = strings.TrimSpace(s.newModel)
	s.newModelPopOpen = false
	s.newEffortPopOpen = false
	s.newSpeedPopOpen = false
	s.newProjectMenuOpen = false

	var tier domain.ServiceTier
	if rt == "codex" {
		tier = domain.EffectiveServiceTier(s.newServiceTier, cfg.ServiceTier)
	}

	if s.writes == nil {
		// Headless/demo mode: create thread locally so UI tests can exercise the full flow.
		created := domain.Thread{
			ID:             "thr-" + domain.ID()[:8],
			ProjectID:      s.project,
			Title:          title,
			Runtime:        rt,
			Model:          strings.TrimSpace(s.newModel),
			PermissionMode: cfg.Mode,
			Effort:         domain.NormalizeEffortLevel(s.newEffort),
			ServiceTier:    tier,
			Branch:         proj.Branch,
		}
		s.snapshot.Threads = append([]domain.Thread{created}, s.snapshot.Threads...)
		s.newDraft = ""
		s.composingNew = false
		s.selectThread(created)
		return
	}

	s.newSending = true
	var t domain.Thread
	s.call("thread.create", app.CreateParams{
		ProjectID:      s.project,
		Title:          title,
		Model:          strings.TrimSpace(s.newModel),
		Runtime:        rt,
		PermissionMode: cfg.Mode,
		Effort:         domain.NormalizeEffortLevel(s.newEffort),
		ServiceTier:    tier,
	}, &t, func(err error) {
		if err != nil {
			s.newSending = false
			return
		}
		s.newDraft = ""
		s.composingNew = false
		s.selectThread(t)
		s.call("run.send", app.TextParams{ThreadID: t.ID, Text: rawText}, nil, func(sendErr error) {
			s.newSending = false
			if sendErr == nil {
				s.session(t.ID).list.ScrollToEnd()
			}
		})
	})
}

func (s *desktop) setThreadMode(threadID string, mode domain.PermissionMode) {
	m := domain.NormalizePermissionMode(mode)
	s.updateThreadConfig(threadID, nil, nil, &m, nil)
}

func (s *desktop) updateThreadConfig(threadID string, model *string, effort *domain.EffortLevel, mode *domain.PermissionMode, tier *domain.ServiceTier) {
	if threadID == "" {
		return
	}
	// Update local snapshot optimistically so dragging sliders and picking models feels instantaneous.
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			if model != nil {
				s.snapshot.Threads[i].Model = strings.TrimSpace(*model)
			}
			if effort != nil {
				s.snapshot.Threads[i].Effort = domain.NormalizeEffortLevel(*effort)
			}
			if mode != nil {
				s.snapshot.Threads[i].PermissionMode = domain.NormalizePermissionMode(*mode)
			}
			if tier != nil {
				s.snapshot.Threads[i].ServiceTier = domain.NormalizeServiceTier(*tier)
			}
			break
		}
	}
	if s.writes == nil {
		return
	}
	s.call("thread.config", app.ThreadConfigParams{
		ThreadID:       threadID,
		Model:          model,
		Effort:         effort,
		PermissionMode: mode,
		ServiceTier:    tier,
	}, nil, nil)
}

func (s *desktop) effectiveThreadMode(t domain.Thread) domain.PermissionMode {
	s.ensureSettingsInit()
	return domain.EffectiveMode(t.PermissionMode, s.runtimeSettings.ConfigFor(t.Runtime).Mode)
}

func (s *desktop) effectiveThreadModel(t domain.Thread) string {
	s.ensureSettingsInit()
	if m := strings.TrimSpace(t.Model); m != "" {
		return m
	}
	return strings.TrimSpace(s.runtimeSettings.ConfigFor(t.Runtime).Model)
}

func (s *desktop) effectiveThreadEffort(t domain.Thread) domain.EffortLevel {
	s.ensureSettingsInit()
	return domain.EffectiveEffort(t.Effort, s.runtimeSettings.ConfigFor(t.Runtime).Effort)
}

func (s *desktop) effectiveThreadSpeed(t domain.Thread) domain.ServiceTier {
	s.ensureSettingsInit()
	if t.Runtime != "codex" {
		return domain.TierStandard
	}
	return domain.EffectiveServiceTier(t.ServiceTier, s.runtimeSettings.ConfigFor("codex").ServiceTier)
}

func (s *desktop) ensureSettingsInit() {
	if s.runtimeSettings.Runtimes == nil {
		s.runtimeSettings = domain.DefaultRuntimeSettings()
	}
	if s.settingsDraft.Runtimes == nil {
		s.settingsDraft = s.runtimeSettings.Clone()
	}
	if s.settingsEnvText == nil {
		s.settingsEnvText = make(map[string]string, len(domain.KnownRuntimes))
		s.syncDraftEnvText()
	}
	if s.settingsRuntime == "" {
		s.settingsRuntime = "codex"
	}
	if s.settingsDataDir == "" {
		s.settingsDataDir = s.client.DataDir
	}
	if s.installJobs == nil {
		s.installJobs = make(map[string]app.InstallJob)
	}
	if s.installOptions == nil {
		s.installOptions = make(map[string][]app.InstallOption, len(domain.KnownRuntimes))
		for _, rt := range domain.KnownRuntimes {
			s.installOptions[rt] = app.InstallOptionsFor(rt)
		}
	}
}

func (s *desktop) syncDraftEnvText() {
	if s.settingsEnvText == nil {
		s.settingsEnvText = make(map[string]string, len(domain.KnownRuntimes))
	}
	for _, rt := range domain.KnownRuntimes {
		s.settingsEnvText[rt] = agent.FormatEnvLines(s.settingsDraft.ConfigFor(rt).Env)
	}
}

func (s *desktop) openSettings(tab int, rt string) {
	s.ensureSettingsInit()
	if tab >= 0 {
		s.settingsTab = tab
	}
	if rt != "" {
		s.settingsRuntime = rt
	}
	s.settings = true
	s.settingsSaved = false
	s.settingsErr = ""
	if s.connected {
		s.loadSettings()
		s.loadInstallStatus()
		if len(s.probes) == 0 {
			s.probe()
		}
	}
}

func (s *desktop) anyInstallRunning() bool {
	for _, j := range s.installJobs {
		if j.State == app.InstallRunning {
			return true
		}
	}
	return false
}

func (s *desktop) loadInstallStatus() {
	if s.ctx == nil {
		return
	}
	go func() {
		var status app.InstallStatusResponse
		err := s.client.Call(s.ctx, "runtime.install.status", "", nil, &status)
		s.post(func() {
			if err != nil {
				return
			}
			s.ensureSettingsInit()
			wasRunning := s.anyInstallRunning()
			s.installJobs = status.Jobs
			if len(status.Options) > 0 {
				s.installOptions = status.Options
			}
			nowRunning := s.anyInstallRunning()
			if nowRunning {
				s.ensureInstallPoll()
			} else if wasRunning {
				s.probe()
			}
		})
	}()
}

func (s *desktop) ensureInstallPoll() {
	if s.installPolling || s.ctx == nil {
		return
	}
	s.installPolling = true
	go func() {
		defer s.post(func() { s.installPolling = false })
		ticker := time.NewTicker(450 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
				var status app.InstallStatusResponse
				err := s.client.Call(s.ctx, "runtime.install.status", "", nil, &status)
				if err != nil {
					return
				}
				running := false
				for _, j := range status.Jobs {
					if j.State == app.InstallRunning {
						running = true
						break
					}
				}
				s.post(func() {
					s.ensureSettingsInit()
					s.installJobs = status.Jobs
					if len(status.Options) > 0 {
						s.installOptions = status.Options
					}
					if !running {
						s.probe()
					}
				})
				if !running {
					return
				}
			}
		}
	}()
}

func (s *desktop) startInstall(rt, method string) {
	s.ensureSettingsInit()
	s.installMethodMenu = false
	if s.installJobs[rt].State == app.InstallRunning {
		return
	}
	if method == "" {
		method = "official"
	}
	s.installJobs[rt] = app.InstallJob{
		Runtime:   rt,
		Method:    method,
		State:     app.InstallRunning,
		Message:   "Installing…",
		StartedAt: time.Now().UTC(),
	}
	if s.writes == nil {
		return
	}
	var job app.InstallJob
	s.call("runtime.install", app.InstallParams{Runtime: rt, Method: method}, &job, func(err error) {
		if err != nil {
			s.installJobs[rt] = app.InstallJob{
				Runtime: rt,
				Method:  method,
				State:   app.InstallFailed,
				Message: err.Error(),
			}
			return
		}
		s.installJobs[rt] = job
		s.ensureInstallPoll()
	})
}

func (s *desktop) cancelInstall(rt string) {
	s.ensureSettingsInit()
	if s.writes == nil {
		j := s.installJobs[rt]
		j.State = app.InstallCancelled
		j.Message = "Installation cancelled."
		s.installJobs[rt] = j
		return
	}
	s.call("runtime.install.cancel", app.InstallParams{Runtime: rt}, nil, func(error) {
		s.loadInstallStatus()
	})
}

func (s *desktop) dismissInstallJob(rt string) {
	if s.installJobs != nil && s.installJobs[rt].State != app.InstallRunning {
		delete(s.installJobs, rt)
	}
}

func (s *desktop) loadSettings() {
	if s.ctx == nil {
		return
	}
	go func() {
		var state app.SettingsState
		err := s.client.Call(s.ctx, "settings.get", "", nil, &state)
		s.post(func() {
			if err != nil {
				return
			}
			dirty := s.settingsLoaded && s.settingsDirty()
			s.runtimeSettings = state.Settings.Clone()
			if state.DataDir != "" {
				s.settingsDataDir = state.DataDir
			}
			s.settingsLoaded = true
			if !dirty {
				s.settingsDraft = s.runtimeSettings.Clone()
				s.syncDraftEnvText()
			}
		})
	}()
}

func (s *desktop) draftSettingsForSave() (domain.RuntimeSettings, error) {
	s.ensureSettingsInit()
	out := s.settingsDraft.Clone()
	for _, rt := range domain.KnownRuntimes {
		cfg := out.ConfigFor(rt)
		vars, err := agent.ParseEnvLines(s.settingsEnvText[rt])
		if err != nil {
			return out, err
		}
		cfg.Env = vars
		out.Runtimes[rt] = cfg
	}
	return app.ValidateRuntimeSettings(out)
}

func (s *desktop) settingsDirty() bool {
	s.ensureSettingsInit()
	for _, rt := range domain.KnownRuntimes {
		a := s.runtimeSettings.ConfigFor(rt)
		b := s.settingsDraft.ConfigFor(rt)
		if strings.TrimSpace(a.Executable) != strings.TrimSpace(b.Executable) ||
			domain.NormalizePermissionMode(a.Mode) != domain.NormalizePermissionMode(b.Mode) ||
			domain.NormalizeEffortLevel(a.Effort) != domain.NormalizeEffortLevel(b.Effort) ||
			strings.TrimSpace(a.Model) != strings.TrimSpace(b.Model) ||
			strings.TrimSpace(a.ExtraArgs) != strings.TrimSpace(b.ExtraArgs) ||
			strings.TrimSpace(agent.FormatEnvLines(a.Env)) != strings.TrimSpace(s.settingsEnvText[rt]) {
			return true
		}
	}
	return false
}

func (s *desktop) saveRuntimeSettings() {
	clean, err := s.draftSettingsForSave()
	if err != nil {
		s.settingsErr = err.Error()
		s.settingsSaved = false
		return
	}
	s.settingsErr = ""
	s.settingsSaved = false
	if s.writes == nil {
		// Headless/demo mode: update locally
		s.runtimeSettings = clean.Clone()
		s.settingsDraft = clean.Clone()
		s.syncDraftEnvText()
		s.settingsSaved = true
		return
	}
	s.settingsSaving = true
	var state app.SettingsState
	s.call("settings.save", clean, &state, func(err error) {
		s.settingsSaving = false
		if err != nil {
			s.settingsErr = err.Error()
			return
		}
		s.runtimeSettings = state.Settings.Clone()
		s.settingsDraft = state.Settings.Clone()
		s.syncDraftEnvText()
		s.settingsSaved = true
		s.settingsErr = ""
		s.probe()
	})
}

func (s *desktop) resetRuntimeDraft(rt string) {
	s.ensureSettingsInit()
	s.settingsDraft.Runtimes[rt] = domain.RuntimeConfig{Mode: domain.ModeDefault}
	s.settingsEnvText[rt] = ""
	s.settingsErr = ""
	s.settingsSaved = false
}

func (s *desktop) pickExecutable(rt string) {
	title := s.tr("Select CLI executable")
	go func() {
		paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: s.win, Directory: false, Title: title})
		s.post(func() {
			if err != nil {
				s.settingsErr = err.Error()
			} else if len(paths) > 0 {
				s.ensureSettingsInit()
				cfg := s.settingsDraft.ConfigFor(rt)
				cfg.Executable = paths[0]
				s.settingsDraft.Runtimes[rt] = cfg
				s.settingsSaved = false
				s.settingsErr = ""
			}
		})
	}()
}

func (s *desktop) probe() {
	if s.probing || s.ctx == nil {
		return
	}
	s.probing = true
	go func() {
		var data map[string]agent.Info
		err := s.client.Call(s.ctx, "probe", "", nil, &data)
		s.post(func() {
			s.probing = false
			if err == nil {
				s.probes = data
			}
		})
	}()
}

func (s *desktop) isSettled(id string) bool {
	if !s.prefs.Settled[id] {
		return false
	}
	switch s.threadState(id) {
	case domain.Queued, domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
		return false
	}
	return true
}

func (s *desktop) setSettled(id string, settled bool) {
	if id == "" {
		return
	}
	if s.prefs.Settled == nil {
		s.prefs.Settled = make(map[string]bool)
	}
	if settled {
		s.prefs.Settled[id] = true
	} else {
		delete(s.prefs.Settled, id)
	}
}

func (s *desktop) persistLayout() {
	if prefsEqual(s.prefs, s.lastPrefs) || s.writes == nil {
		return
	}
	p := clonePrefs(s.prefs)
	s.lastPrefs = clonePrefs(p)
	s.queue(func(context.Context) { _ = writePrefs(s.client.DataDir, p) })
}

func writePrefs(dir string, p prefs) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".layout-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(p)
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	return os.Rename(f.Name(), filepath.Join(dir, "layout.json"))
}
