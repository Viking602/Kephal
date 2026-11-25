package ui

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
	"vortex/internal/workspace"
)

const (
	atelierRailWidth     float32 = 48
	sidebarSnapThreshold float32 = 148
	sidebarExpandDragMin float32 = 108
	sidebarMinWidth      float32 = 216
	sidebarDefaultWidth  float32 = 264
	sidebarMaxWidth      float32 = 380
)

func clampSidebarWidth(w float32) float32 {
	if w < sidebarMinWidth {
		return sidebarMinWidth
	}
	if w > sidebarMaxWidth {
		return sidebarMaxWidth
	}
	return w
}

const defaultGlassTransparency = 60

func clampGlassTransparency(v int) int {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}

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
	ProjectsCollapsed            bool
	ReduceMotion                 bool
	GlassTransparency            *int
	FavoriteModels               map[string]bool
	PinnedAgents                 []string
	HiddenAgents                 []string
	AgentOrder                   []string
	LastRuntime, LastModel       string
	WindowWidth, WindowHeight    int
	WindowMaximized              bool
	WindowCustomSize             bool
}

func (p prefs) glassTransparency() int {
	if p.GlassTransparency == nil {
		return defaultGlassTransparency
	}
	return clampGlassTransparency(*p.GlassTransparency)
}

func (p *prefs) setGlassTransparency(v int) {
	clamped := clampGlassTransparency(v)
	p.GlassTransparency = &clamped
}

func clonePrefs(p prefs) prefs {
	if p.GlassTransparency != nil {
		v := clampGlassTransparency(*p.GlassTransparency)
		p.GlassTransparency = &v
	}
	p.Settled = maps.Clone(p.Settled)
	p.FavoriteModels = maps.Clone(p.FavoriteModels)
	p.PinnedAgents = slices.Clone(p.PinnedAgents)
	p.HiddenAgents = slices.Clone(p.HiddenAgents)
	p.AgentOrder = slices.Clone(p.AgentOrder)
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
		a.ProjectsCollapsed == b.ProjectsCollapsed &&
		a.ReduceMotion == b.ReduceMotion &&
		a.glassTransparency() == b.glassTransparency() &&
		a.LastRuntime == b.LastRuntime &&
		a.LastModel == b.LastModel &&
		a.WindowWidth == b.WindowWidth &&
		a.WindowHeight == b.WindowHeight &&
		a.WindowMaximized == b.WindowMaximized &&
		a.WindowCustomSize == b.WindowCustomSize &&
		maps.Equal(a.Settled, b.Settled) &&
		maps.Equal(a.FavoriteModels, b.FavoriteModels) &&
		slices.Equal(a.PinnedAgents, b.PinnedAgents) &&
		slices.Equal(a.HiddenAgents, b.HiddenAgents) &&
		slices.Equal(a.AgentOrder, b.AgentOrder)
}

type sessionView struct {
	draft, savedDraft     string
	loadedDraft           bool
	editingDraft          bool
	sending               bool
	sentMessage           messageLaunch
	attachments           []domain.Attachment
	skills                []domain.SkillInvocation
	slashMenu             slashMenuState
	list                  ui.ListState
	timelineScroll        ui.ScrollState
	lastTimelineY         float32
	scrollUntil           time.Time
	timelineCount         int
	history               []domain.Entry
	timelineLoaded        bool
	loadingSince          time.Time
	older                 bool
	paged                 bool
	fetching              bool
	fetchingSince         time.Time
	olderReveal           olderHistoryReveal
	expanded              map[string]bool
	seenLiveRuns          map[string]bool
	seenLiveReasoning     map[string]bool
	streamedRuns          map[string]bool
	historySeeded         bool
	knownEntries          map[string]struct{}
	liveArrived           map[string]bool
	entryRevealing        map[string]bool
	turnSettle            map[string]*runSettleState
	disclosureAnims       map[string]*disclosureAnim
	liveSegGrace          map[string]time.Time
	liveSegGraceActive    map[string]bool
	liveReasonGrace       map[string]time.Time
	liveReasonGraceActive map[string]bool
	queueCollapsed        bool
	editingQueueID        string
	editingQueueDraft     string
	planCapsuleOpen       bool
	planDismissedID       string
}

func shortcut(key string) string {
	if ui.Cmd == ui.Super {
		return "⌘" + key
	}
	return "Ctrl+" + key
}

type panelView struct {
	dir                                        string
	fileFilter                                 string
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
	// msgAppear notes when each assistant message was first seen streaming (zero time:
	// first seen already complete, e.g. history), so arrival motion never replays.
	msgAppear map[string]time.Time

	ctx                          context.Context
	client                       ipc.Client
	ensure                       func(context.Context) error
	win                          *mygo.Window
	target                       atomic.Value
	changes                      chan struct{}
	retryConnectCh               chan struct{}
	writes                       chan func(context.Context)
	connected                    bool
	starting                     bool
	wasDisconnected              bool
	disconnectDismissed          bool
	reconnectedUntil             time.Time
	shuttingDown                 bool
	closing                      atomic.Bool
	snapshot                     domain.Snapshot
	selected                     string
	lastRenderedThreadID         string
	panelResetAnim               bool
	sidebarDragActive            bool
	sidebarDragMoved             bool
	sidebarDragRawW              float32
	sidebarDragStartCollapsed    bool
	project                      string
	sessions                     map[string]*sessionView
	panels                       map[string]*panelView
	editStatsCache               map[string]cachedEditStats
	timelineCache                timelineCache
	lastThemeKey                 string
	lastAppIconKey               string
	themeSnapFrames              int
	themeWave                    themeWaveState
	glassSliderVal               float64
	glassSliderDragging          bool
	prefs                        prefs
	lastPrefs                    prefs
	draftTimer                   *time.Timer
	notice                       string
	needsConfirm                 bool
	confirmTitle                 string
	confirmLabel                 string
	confirmPath                  string
	confirmAction                string
	confirm                      func()
	settings                     bool
	settingsTab                  int
	settingsPageAnim             settingsRevealAnim
	settingsSubAnim              settingsRevealAnim
	settingsQuotaEntered         time.Time
	settingsRuntime              string
	settingsRuntimeQuery         string
	settingsRuntimePopOpen       bool
	settingsProjectID            string
	settingsProjectPopOpen       bool
	settingsProjectQuery         string
	settingsProjectNameID        string
	settingsProjectNameDraft     string
	settingsProjectNameFocused   bool
	settingsProjectIconPopOpen   bool
	settingsProjectIconText      string
	settingsProjectModelPopOpen  bool
	settingsProjectEffortPopOpen bool
	settingsProjectWorkspaceMenu bool
	settingsTitleModelPopOpen    bool
	titleGenInFlight             map[string]bool
	runtimeSettings              domain.RuntimeSettings
	settingsDraft                domain.RuntimeSettings
	settingsEnvText              map[string]string
	settingsEnvOpen              bool
	settingsLoaded               bool
	settingsSaving               bool
	settingsSaved                bool
	settingsErr                  string
	settingsDataDir              string
	ext                          extUIState
	paletteOpen                  bool
	paletteQuery                 string
	paletteIndex                 int
	paletteFocus                 bool
	picker                       projectPickerState
	composingNew                 bool
	newDraft                     string
	newAttachments               []domain.Attachment
	newSkills                    []domain.SkillInvocation
	newSlashMenu                 slashMenuState
	runtimeCommands              map[string][]domain.AgentCommand
	runtimeCmdFetching           map[string]bool
	runtimeCmdProbeGen           int
	newDraftFocus                bool
	newSending                   bool
	newModel                     string
	newRuntime                   string
	newEffort                    domain.EffortLevel
	newModelEfforts              map[string]domain.EffortLevel
	newServiceTier               domain.ServiceTier
	newOrchestrator              *domain.OrchestratorConfig
	newPermMode                  domain.PermissionMode
	newPermMenuOpen              bool
	newModelPopOpen              bool
	newEffortPopOpen             bool
	newSpeedPopOpen              bool
	newProjectMenuOpen           bool
	modelPopOpen                 bool
	effortPopOpen                bool
	speedPopOpen                 bool
	composerPermMenuOpen         bool
	composerSpeedMenuOpen        bool
	effortSliders                map[string]*effortSliderState
	ultraHints                   map[string]*ultraHintState
	modelSearch                  string
	modelSearchFocus             bool
	modelSelectedIdx             int
	modelLastSearchKey           string
	modelListScroll              ui.ScrollState
	modelRailScroll              ui.ScrollState
	modelRailHoverRT             string
	modelAgentMenuRT             string
	modelManageOpen              bool
	modelRailItemRects           map[string]ui.Rect
	modelRailBarRect             ui.Rect
	modelProviderTab             string
	modelPrevTab                 string
	modelTabAnimDir              float32
	modelTabSwitchGen            int
	modelTabSwitchAt             time.Time
	modelPrevEffort              domain.EffortLevel
	modelEffortAnimDir           float32
	modelEffortSwitchGen         int
	modelDeckLastKey             string
	modelDeckSwitchGen           int
	debugPreviewDisabledPicker   bool
	modelPillBarRect             ui.Rect
	modelPillRects               map[string]ui.Rect
	modelSpeedBarRect            ui.Rect
	modelSpeedRects              map[string]ui.Rect
	modelPermMenuOpen            bool
	quickSpeedMenuOpen           bool
	quotaPopOpen                 bool
	lastTurnQuotaProbe           map[string]time.Time
	statsPopOpen                 bool
	contextPopOpen               bool
	contextWindowOptionsOpen     bool
	hoveredQuotaRT               string
	usagePinnedQuotaRT           string
	usageSchedDayFilter          int // 0 = all days, 1..7 = pinned day index + 1
	usageSchedHoveredDay         int // 0 = none, 1..7 = hovered day index + 1
	quotaCockpitEntered          time.Time
	quotaCockpitOpen             bool
	usageStats                   domain.UsageStats
	usageStatsLoaded             bool
	usageTrendMetric             int // 0 = turns, 1 = tokens
	usageAgentMetric             int // 0 = tokens, 1 = sessions
	usageHoveredDay              int // -1 = none
	settingsModelPopOpen         bool
	customModelDraft             string
	modeMenuOpen                 bool
	hostName                     string
	navHistory                   []string
	navPos                       int
	sidebarListRect              ui.Rect
	sidebarRowRects              map[string]ui.Rect
	sidebarGlideActive           bool
	sessionSwitchGen             int
	sessionSwitchDir             float32
	contentRevealGen             int
	contentRevealDir             float32
	contentRevealAnim            contentRevealAnim
	handoff                      handoffView
	review                       domain.Review
	reviewOpen                   bool
	subagentPanelOpen            bool
	subagentFilterAgent          string
	selectedSubagentID           string
	page                         int
	narrowPage                   int
	search                       string
	searchFocus                  bool
	filterMenuOpen               bool
	projectFilterQuery           string
	projectFilterFocus           bool
	filterProject                string
	filterProjects               []string
	filterActiveOnly             bool
	collapsed                    map[string]bool
	probes                       map[string]agent.Info
	probing                      bool
	probingRT                    map[string]bool
	installJobs                  map[string]app.InstallJob
	installOptions               map[string][]app.InstallOption
	installPolling               bool
	installMethodMenu            bool
	imageViewer                  imageLightboxState
}

func Run(client ipc.Client, ensure func(context.Context) error, onExit func()) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &desktop{
		ctx:             ctx,
		client:          client,
		ensure:          ensure,
		changes:         make(chan struct{}, 1),
		retryConnectCh:  make(chan struct{}, 1),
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
		hostName:        localHostDisplayName(),
		navPos:          -1,
		usageHoveredDay: -1,
	}
	s.prefs = prefs{
		Language:         "zh-Hans",
		Appearance:       "light",
		Theme:            "spring-missive",
		Sidebar:          sidebarDefaultWidth,
		Main:             62,
		TerminalSplit:    70,
		BottomTab:        1,
		SettledCollapsed: true,
	}
	if b, err := os.ReadFile(filepath.Join(client.DataDir, "layout.json")); err == nil {
		_ = json.Unmarshal(b, &s.prefs)
	}
	if loadedSettings, err := app.LoadRuntimeSettings(client.DataDir); err == nil {
		s.runtimeSettings = loadedSettings
		s.settingsDraft = loadedSettings.Clone()
	}
	if cachedProbes := app.LoadProbeCache(client.DataDir, s.runtimeSettings); len(cachedProbes) > 0 {
		s.probes = cachedProbes
	}
	if s.prefs.LayoutVersion < 2 {
		s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	}
	if s.prefs.LayoutVersion < 3 {
		s.prefs.LayoutVersion = 3
		s.prefs.SettledCollapsed = true
		if !isValidThemePreset(s.prefs.Theme) {
			s.prefs.Theme = "nebula"
		}
	}
	if s.prefs.LayoutVersion < 4 {
		s.prefs.LayoutVersion = 4
		if !isValidThemePreset(s.prefs.Theme) || s.prefs.Theme == "nebula" {
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = "light"
		}
	}
	if !isValidThemePreset(s.prefs.Theme) {
		s.prefs.Theme = "spring-missive"
	}
	if s.prefs.TerminalSplit == 0 {
		s.prefs.TerminalSplit = 70
	}
	s.prefs.Sidebar = clampSidebarWidth(s.prefs.Sidebar)
	s.prefs.Main = max(42, min(78, s.prefs.Main))
	s.prefs.TerminalSplit = max(40, min(84, s.prefs.TerminalSplit))
	if s.prefs.Settled == nil {
		s.prefs.Settled = make(map[string]bool)
	}
	s.lastPrefs = clonePrefs(s.prefs)
	s.selected = s.prefs.Thread
	s.target.Store(s.selected)
	var closeOnce sync.Once
	shutdownAll := func() {
		closeOnce.Do(func() {
			s.closing.Store(true)
			s.close()
			cancel()
			if onExit != nil {
				onExit()
			}
		})
	}
	mygo.App.OnQuit(shutdownAll)
	mygo.App.WhenReady(func() {
		initDark := s.prefs.Appearance == "dark"
		initPal := resolvePalette(s.prefs.Theme, initDark, ui.Preferences{})
		if runtime.GOOS == "darwin" {
			if pngBytes := vortexAppIconPNG(initPal, true); len(pngBytes) > 0 {
				_ = mygo.App.Dock.SetIcon(pngBytes)
			}
		}
		workArea := mygo.Screen.PrimaryDisplay().WorkArea
		initW, initH, initMax := resolveInitialWindowSize(s.prefs, workArea.Width, workArea.Height)
		s.win = mygo.NewWindow(mygo.WindowOptions{
			Title:                "Vortex",
			Width:                initW,
			Height:               initH,
			MinWidth:             windowMinW,
			MinHeight:            windowMinH,
			Maximized:            initMax,
			TitleBarStyle:        mygo.TitleBarHidden,
			TitleBarHeight:       44,
			TrafficLightPosition: &mygo.Point{X: 16, Y: 15},
			BackgroundColor:      "light-dark(#F4F1FF, #110E24)",
			Content:              ui.View(s.view),
		})
		if runtime.GOOS != "darwin" {
			if pngBytes := vortexAppIconPNG(initPal, false); len(pngBytes) > 0 {
				_ = s.win.SetIcon(pngBytes)
			}
		}
		if s.prefs.Appearance == "light" || s.prefs.Appearance == "dark" {
			s.lastAppIconKey = fmt.Sprintf("%s|%t", s.prefs.Theme, initDark)
		}
		s.attachWindowSizeTracking(initW, initH, initMax)
		s.win.OnClosed(func() { mygo.App.Quit() })
		go s.writeLoop()
		go s.watch()
		go s.quotaRefreshLoop()
	})
	err := mygo.App.Run()
	shutdownAll()
	return err
}

func (s *desktop) syncAppIcon(p palette, themeKey string) {
	if s.win == nil || s.lastAppIconKey == themeKey {
		return
	}
	s.lastAppIconKey = themeKey
	if runtime.GOOS == "darwin" {
		if pngBytes := vortexAppIconPNG(p, true); len(pngBytes) > 0 {
			_ = mygo.App.Dock.SetIcon(pngBytes)
		}
		return
	}
	if pngBytes := vortexAppIconPNG(p, false); len(pngBytes) > 0 {
		_ = s.win.SetIcon(pngBytes)
	}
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

func (s *desktop) retryConnect() {
	s.disconnectDismissed = false
	if s.retryConnectCh != nil {
		select {
		case s.retryConnectCh <- struct{}{}:
		default:
		}
	}
	s.wake()
}

func (s *desktop) watch() {
	attached := false
	for s.ctx.Err() == nil && !s.closing.Load() {
		if !attached {
			if s.closing.Load() {
				return
			}
			err := s.ensure(s.ctx)
			if err != nil {
				s.post(func() {
					s.starting, s.connected = false, false
					s.wasDisconnected = true
					s.disconnectDismissed = false
					s.reconnectedUntil = time.Time{}
				})
				if !s.wait(2 * time.Second) {
					return
				}
				continue
			}
			attached = true
			s.post(func() {
				if s.wasDisconnected {
					s.reconnectedUntil = time.Now().Add(2 * time.Second)
				}
				s.starting, s.connected, s.wasDisconnected, s.disconnectDismissed = false, true, false, false
				s.notice = ""
				s.loadSettings()
				s.loadInstallStatus()
				s.probe()
			})
		}
		id := s.target.Load().(string)
		var snap domain.Snapshot
		if err := s.client.Call(s.ctx, "snapshot", "", app.ThreadParams{ThreadID: id}, &snap); err != nil {
			attached = false
			s.post(func() {
				s.connected = false
				s.wasDisconnected = true
				s.disconnectDismissed = false
				s.reconnectedUntil = time.Time{}
			})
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
		var woke atomic.Bool
		done := make(chan struct{})
		go func() {
			select {
			case <-s.changes:
				woke.Store(true)
				cancel()
			case <-done:
			}
		}()
		err := s.client.Call(ctx, "events", "", app.EventsParams{After: seq, WaitMillis: 850}, &events)
		close(done)
		cancel()
		if err != nil {
			if woke.Load() && s.ctx.Err() == nil {
				return true
			}
			s.post(func() {
				s.connected = false
				s.wasDisconnected = true
				s.disconnectDismissed = false
				s.reconnectedUntil = time.Time{}
			})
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
			if e.Kind == "RunFinished" && e.ThreadID != "" {
				tid := e.ThreadID
				s.post(func() {
					s.refreshQuotaAfterRun(tid)
				})
			}
		}
		if len(events) > 0 {
			live := false
			toolUpdateOnly := true
			for _, e := range events {
				switch e.Kind {
				case "TextDelta", "ToolStarted", "ToolFinished", "TurnChanges", "RunFinished":
					live = true
					toolUpdateOnly = false
				case "ToolUpdated":
					live = true
				default:
					toolUpdateOnly = false
				}
			}
			switch {
			case toolUpdateOnly && live:
				// Throttle high-frequency ToolUpdated output streaming to 10Hz (tool-calls-v3 §2 / §7.1 #4).
				_ = s.wait(100 * time.Millisecond)
			case live:
				_ = s.wait(8 * time.Millisecond)
			default:
				_ = s.wait(18 * time.Millisecond)
			}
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
	case <-s.retryConnectCh:
		return true
	case <-timer.C:
		return true
	}
}

func (s *desktop) useSnapshot(id string, snap domain.Snapshot) {
	if id != s.selected {
		return
	}
	s.snapshot = snap
	if s.filterProject != "" && s.projectFor(s.filterProject).ID == "" {
		s.filterProject = ""
	}
	if s.project != "" && s.projectFor(s.project).ID == "" {
		s.project = ""
	}
	if s.project == "" && len(snap.Projects) > 0 {
		s.project = snap.Projects[0].ID
	}
	if s.selected != "" {
		if _, ok := s.current(); !ok {
			s.closeSessionSidePanels()
			s.selected = ""
			s.prefs.Thread = ""
			s.target.Store("")
			if len(snap.Threads) > 0 && !s.composingNew {
				s.selectThread(snap.Threads[0])
			}
			return
		}
	}
	if id == "" && len(snap.Threads) > 0 && !s.composingNew {
		s.selectThread(snap.Threads[0])
		return
	}
	if t, ok := s.current(); ok {
		if s.project == "" {
			s.project = t.ProjectID
		}
		view := s.session(t.ID)
		wasLoaded := view.timelineLoaded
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
		if len(view.history) > 0 {
			present := make(map[string]struct{}, len(snap.Timeline))
			for _, e := range snap.Timeline {
				present[e.ID] = struct{}{}
			}
			minSeq := int64(0)
			if len(snap.Timeline) > 0 {
				minSeq = snap.Timeline[0].Seq
			}
			view.history = slices.DeleteFunc(view.history, func(e domain.Entry) bool {
				if e.Kind != "handoff" || e.Status != "pending" {
					return false
				}
				if snap.HasOlder && e.Seq < minSeq {
					return false
				}
				_, ok := present[e.ID]
				return !ok
			})
		}
		view.merge(snap.Timeline, snap.HasOlder)
		view.timelineLoaded = true
		view.loadingSince = time.Time{}
		if !wasLoaded {
			s.triggerContentReveal(s.sessionSwitchDir)
		}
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

func localHostDisplayName() string {
	if runtime.GOOS == "darwin" {
		if out, err := exec.Command("scutil", "--get", "ComputerName").Output(); err == nil {
			if name := strings.TrimSpace(string(out)); name != "" {
				return name
			}
		}
	}
	h, err := os.Hostname()
	if err != nil || strings.TrimSpace(h) == "" {
		return "Workstation"
	}
	h = strings.TrimSuffix(strings.TrimSpace(h), ".local")
	h = strings.ReplaceAll(h, "-", " ")
	return h
}

func (s *desktop) displayHostName() string {
	if s.hostName != "" {
		return s.hostName
	}
	s.hostName = localHostDisplayName()
	return s.hostName
}

// closeSessionSidePanels closes all session-scoped sidebars and drawers
// (subagent panel, right workspace inspector, bottom terminal/verification drawer,
// and image viewer) so panels from one thread never leak into another thread.
func (s *desktop) closeSessionSidePanels() {
	s.subagentPanelOpen = false
	s.selectedSubagentID = ""
	s.subagentFilterAgent = ""
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.imageViewer.open = false
	s.panelResetAnim = true
}

func (s *desktop) triggerContentReveal(dir float32) {
	s.contentRevealDir = dir
	s.contentRevealGen++
}

func (s *desktop) triggerSessionSwitch(fromID, toID string) {
	var dir float32
	if fromID != "" && toID != "" && s.sidebarRowRects != nil {
		fromR, okFrom := s.sidebarRowRects[fromID]
		toR, okTo := s.sidebarRowRects[toID]
		if okFrom && okTo {
			switch {
			case toR.Y > fromR.Y+1:
				dir = 1
			case toR.Y < fromR.Y-1:
				dir = -1
			}
		}
	}
	s.sessionSwitchDir = dir
	s.sessionSwitchGen++
}

func (s *desktop) selectThread(t domain.Thread) {
	s.selectThreadWithHistory(t, true)
}

func (s *desktop) selectThreadWithHistory(t domain.Thread, record bool) {
	if s.collapsed == nil {
		s.collapsed = make(map[string]bool)
	}
	wasComposing := s.composingNew
	prevSelected := s.selected
	s.collapsed[t.ProjectID] = false
	s.composingNew = false
	s.settings = false
	s.contextPopOpen = false
	s.statsPopOpen = false
	if record && t.ID != "" {
		if s.navPos < 0 || s.navPos >= len(s.navHistory) || s.navHistory[s.navPos] != t.ID {
			if s.navPos >= 0 && s.navPos+1 < len(s.navHistory) {
				s.navHistory = s.navHistory[:s.navPos+1]
			}
			s.navHistory = append(s.navHistory, t.ID)
			if len(s.navHistory) > 32 {
				s.navHistory = s.navHistory[len(s.navHistory)-32:]
			}
			s.navPos = len(s.navHistory) - 1
		}
	}
	if t.ID == prevSelected {
		if wasComposing {
			s.triggerSessionSwitch("", t.ID)
			if s.writes == nil || s.session(t.ID).timelineLoaded {
				s.triggerContentReveal(-1)
			}
		}
		return
	}
	if wasComposing {
		s.triggerSessionSwitch("", t.ID)
	} else {
		s.triggerSessionSwitch(prevSelected, t.ID)
	}
	if s.writes == nil || s.session(t.ID).timelineLoaded {
		s.triggerContentReveal(s.sessionSwitchDir)
	} else {
		// Wait to play content entrance animation until useSnapshot loads this thread's history.
		s.contentRevealAnim.seenGen = s.contentRevealGen
		s.contentRevealAnim.active = false
		s.session(t.ID).loadingSince = time.Time{}
	}
	s.flushDraft(prevSelected)
	s.closeSessionSidePanels()
	s.selected, s.project, s.prefs.Thread = t.ID, t.ProjectID, t.ID
	s.snapshot.Approvals = nil
	s.target.Store(t.ID)
	s.notice = ""
	s.wake()
	s.refreshPanel()
}

func (s *desktop) canNavBack() bool {
	return s.navPos > 0 && len(s.navHistory) > 1
}

func (s *desktop) canNavForward() bool {
	return s.navPos >= 0 && s.navPos+1 < len(s.navHistory)
}

func (s *desktop) navBack() {
	if !s.canNavBack() {
		return
	}
	s.navPos--
	id := s.navHistory[s.navPos]
	for _, th := range s.snapshot.Threads {
		if th.ID == id {
			s.selectThreadWithHistory(th, false)
			return
		}
	}
}

func (s *desktop) navForward() {
	if !s.canNavForward() {
		return
	}
	s.navPos++
	id := s.navHistory[s.navPos]
	for _, th := range s.snapshot.Threads {
		if th.ID == id {
			s.selectThreadWithHistory(th, false)
			return
		}
	}
}

func (s *desktop) call(method string, args, result any, after func(error)) {
	s.callWithNotice(method, args, result, true, after)
}

func (s *desktop) callQuiet(method string, args, result any, after func(error)) {
	s.callWithNotice(method, args, result, false, after)
}

func (s *desktop) callWithNotice(method string, args, result any, reportNotice bool, after func(error)) {
	id := domain.ID()
	s.queue(func(ctx context.Context) {
		err := s.client.Call(ctx, method, id, args, result)
		var remote *ipc.Error
		if err != nil && !errors.As(err, &remote) && ctx.Err() == nil {
			err = s.client.Call(ctx, method, id, args, result)
		}
		s.post(func() {
			if err != nil && reportNotice {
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
	rawDraft := v.draft
	text := strings.TrimSpace(rawDraft)
	var atts []domain.Attachment
	var skills []domain.SkillInvocation
	if method == "run.send" && len(v.attachments) > 0 {
		atts = append([]domain.Attachment(nil), v.attachments...)
	}
	if method == "run.send" && len(v.skills) > 0 {
		skills = append([]domain.SkillInvocation(nil), v.skills...)
	}
	if (text == "" && len(atts) == 0 && len(skills) == 0) || v.sending {
		return
	}
	s.setSettled(id, false)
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
				Attachments: atts, Skills: skills,
			}
			s.snapshot.Runs = append([]domain.Run{newRun}, s.snapshot.Runs...)
			v.markMessageSent(newRun.ID)
		}
		v.draft, v.savedDraft, v.editingDraft = "", "", false
		if method == "run.send" {
			v.attachments = nil
			v.skills = nil
			v.slashMenu.manualOpen = false
			v.slashMenu.dismissedDraft = ""
		}
		v.list.ScrollToEnd()
		return
	}
	s.flushDraft(id)
	v.sending = true
	var input any = app.TextParams{ThreadID: id, Text: text, Attachments: atts, Skills: skills}
	if method == "run.steer" {
		input = app.SteerParams{RunID: run, Text: text}
	}
	var sent domain.Run
	s.call(method, input, &sent, func(err error) {
		v.sending = false
		if err == nil {
			v.savedDraft = ""
			if method == "run.send" {
				v.attachments = nil
				v.skills = nil
				v.slashMenu.manualOpen = false
				v.slashMenu.dismissedDraft = ""
				v.markMessageSent(sent.ID)
			}
			if rawDraft == v.draft || strings.TrimSpace(v.draft) == text {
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

func (s *desktop) projectThreadCount(projectID string) int {
	n := 0
	for _, th := range s.snapshot.Threads {
		if th.ProjectID == projectID {
			n++
		}
	}
	return n
}

func (s *desktop) projectHasActiveRun(projectID string) bool {
	for _, th := range s.snapshot.Threads {
		if th.ProjectID != projectID {
			continue
		}
		switch s.threadState(th.ID) {
		case domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
			return true
		}
	}
	return false
}

func (s *desktop) upsertProjectLocally(proj domain.Project) {
	if proj.ID == "" {
		return
	}
	for i := range s.snapshot.Projects {
		if s.snapshot.Projects[i].ID == proj.ID {
			s.snapshot.Projects[i] = proj
			return
		}
	}
	s.snapshot.Projects = append(s.snapshot.Projects, proj)
}

func (s *desktop) confirmRemoveProject(proj domain.Project) {
	if proj.ID == "" {
		return
	}
	if s.projectHasActiveRun(proj.ID) {
		s.notice = fmt.Sprintf(s.tr("Project %q still has an active running session. Stop it before removing."), proj.Name)
		return
	}
	count := s.projectThreadCount(proj.ID)
	var msg string
	if count > 0 {
		msg = fmt.Sprintf(s.tr("Remove project %q from Vortex? This clears %d in-app session(s) only. Local files will NOT be touched."), proj.Name, count)
	} else {
		msg = fmt.Sprintf(s.tr("Remove project %q from Vortex? Local files will NOT be touched."), proj.Name)
	}
	s.askWithPath(s.tr("Remove project"), msg, proj.Path, s.tr("Remove from Vortex"), func() {
		s.removeProject(proj)
	})
}

func (s *desktop) removeProject(proj domain.Project) {
	if proj.ID == "" {
		return
	}
	if s.writes == nil {
		s.applyProjectRemovedLocally(proj.ID)
		return
	}
	s.call("project.remove", app.ProjectRemoveParams{ProjectID: proj.ID}, nil, func(err error) {
		if err == nil {
			s.applyProjectRemovedLocally(proj.ID)
		}
	})
}

func (s *desktop) applyProjectRemovedLocally(projectID string) {
	removedThreads := make(map[string]bool)
	keptThreads := make([]domain.Thread, 0, len(s.snapshot.Threads))
	for _, th := range s.snapshot.Threads {
		if th.ProjectID == projectID {
			removedThreads[th.ID] = true
			delete(s.sessions, th.ID)
			delete(s.panels, th.ID)
			if s.prefs.Settled != nil {
				delete(s.prefs.Settled, th.ID)
			}
			continue
		}
		keptThreads = append(keptThreads, th)
	}
	s.snapshot.Threads = keptThreads

	keptProjects := make([]domain.Project, 0, len(s.snapshot.Projects))
	for _, pr := range s.snapshot.Projects {
		if pr.ID != projectID {
			keptProjects = append(keptProjects, pr)
		}
	}
	s.snapshot.Projects = keptProjects

	if len(removedThreads) > 0 {
		keptRuns := make([]domain.Run, 0, len(s.snapshot.Runs))
		for _, r := range s.snapshot.Runs {
			if !removedThreads[r.ThreadID] {
				keptRuns = append(keptRuns, r)
			}
		}
		s.snapshot.Runs = keptRuns

		keptApprovals := make([]domain.Approval, 0, len(s.snapshot.Approvals))
		for _, a := range s.snapshot.Approvals {
			if !removedThreads[a.ThreadID] {
				keptApprovals = append(keptApprovals, a)
			}
		}
		s.snapshot.Approvals = keptApprovals

		keptTasks := make([]domain.Task, 0, len(s.snapshot.Tasks))
		for _, tk := range s.snapshot.Tasks {
			if !removedThreads[tk.SourceThreadID] && !removedThreads[tk.TargetThreadID] && !removedThreads[tk.WorkerThreadID] {
				keptTasks = append(keptTasks, tk)
			}
		}
		s.snapshot.Tasks = keptTasks

		keptNav := make([]string, 0, len(s.navHistory))
		for _, tid := range s.navHistory {
			if !removedThreads[tid] {
				keptNav = append(keptNav, tid)
			}
		}
		s.navHistory = keptNav
		if s.navPos >= len(s.navHistory) {
			s.navPos = len(s.navHistory) - 1
		}
	}

	if s.filterProject == projectID {
		s.filterProject = ""
	}
	if len(s.filterProjects) > 0 {
		s.filterProjects = slices.DeleteFunc(slices.Clone(s.filterProjects), func(id string) bool {
			return id == projectID
		})
		if len(s.filterProjects) == 1 {
			s.filterProject = s.filterProjects[0]
		}
	}
	if s.settingsProjectID == projectID {
		s.settingsProjectID = ""
		s.settingsProjectNameID = ""
		if all := s.sortedAllProjects(); len(all) > 0 {
			s.settingsProjectID = all[0].ID
		}
	}
	if s.project == projectID {
		if vis := s.sortedVisibleProjects(); len(vis) > 0 {
			s.project = vis[0].ID
		} else if len(s.snapshot.Projects) > 0 {
			s.project = s.snapshot.Projects[0].ID
		} else {
			s.project = ""
		}
	}
	if removedThreads[s.selected] {
		s.closeSessionSidePanels()
		s.selected = ""
		s.prefs.Thread = ""
		s.target.Store("")
		if len(s.snapshot.Threads) > 0 {
			s.selectThreadWithHistory(s.snapshot.Threads[0], false)
		} else {
			s.composingNew = false
		}
	} else if len(s.snapshot.Projects) == 0 {
		s.composingNew = false
	}
	if s.writes != nil {
		s.wake()
	}
}

func (s *desktop) openNewFor(projectID string) {
	if projectID != "" {
		s.project = projectID
	}
	s.openNew()
}

func (s *desktop) openNew() {
	s.ensureSettingsInit()
	wasComposing := s.composingNew
	s.closeSessionSidePanels()
	s.settings = false
	s.composingNew = true
	if !wasComposing {
		s.triggerSessionSwitch(s.selected, "")
		s.triggerContentReveal(1)
	}
	s.newDraftFocus = true
	s.newModelPopOpen = false
	s.newEffortPopOpen = false
	s.quickSpeedMenuOpen = false
	s.newProjectMenuOpen = false
	s.narrowPage = 1

	if s.project == "" {
		if vis := s.sortedVisibleProjects(); len(vis) > 0 {
			s.project = vis[0].ID
		} else if len(s.snapshot.Projects) > 0 {
			s.project = s.snapshot.Projects[0].ID
		}
	}
	activeProj := s.projectFor(s.project)

	// Prefer project-specific default runtime/model/effort/speed when configured;
	// otherwise remember last-used available runtime + model.
	chosenRT := ""
	if activeProj.DefaultRuntime != "" && s.probes[activeProj.DefaultRuntime].Available {
		chosenRT = activeProj.DefaultRuntime
	}
	if chosenRT == "" && s.prefs.LastRuntime != "" && s.probes[s.prefs.LastRuntime].Available {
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
	liveModels := s.runtimeModels(chosenRT)
	projMatchesRT := activeProj.DefaultRuntime == "" || activeProj.DefaultRuntime == chosenRT
	if projMatchesRT && activeProj.DefaultModel != "" {
		s.newModel = activeProj.DefaultModel
	} else if s.prefs.LastRuntime == chosenRT && s.prefs.LastModel != "" &&
		(len(liveModels) == 0 || s.hasLiveModel(chosenRT, s.prefs.LastModel)) {
		s.newModel = s.prefs.LastModel
	} else if cfg.Model != "" {
		s.newModel = cfg.Model
	} else if def, ok := s.defaultModelFor(chosenRT); ok {
		s.newModel = def.ID
	} else {
		s.newModel = ""
	}
	if len(liveModels) == 0 && !s.isProbingRuntime(chosenRT) {
		s.probe()
	}
	if projMatchesRT && activeProj.DefaultEffort != domain.EffortDefault {
		s.newEffort = activeProj.DefaultEffort
	} else {
		s.newEffort = cfg.Effort
	}
	s.newModelEfforts = make(map[string]domain.EffortLevel)
	effInitModel := s.effectiveModelID(chosenRT, s.newModel, cfg.Model)
	if k := domain.ModelEffortKey(chosenRT, effInitModel); k != "" {
		s.newModelEfforts[k] = s.resolvedEffort(chosenRT, effInitModel, s.newEffort)
	}
	s.newPermMode = domain.EffectiveMode("", cfg.Mode)
	s.newPermMenuOpen = false
	if domain.RuntimeSupportsSpeed(chosenRT) {
		if projMatchesRT && activeProj.DefaultServiceTier != domain.TierDefault {
			s.newServiceTier = domain.NormalizeServiceTier(activeProj.DefaultServiceTier)
		} else {
			// Preserve TierDefault ("") when Vortex settings leave speed blank so each
			// Codex model inherits its real probed default (including ~/.codex/config.toml).
			s.newServiceTier = domain.NormalizeServiceTier(cfg.ServiceTier)
		}
	} else {
		s.newServiceTier = domain.TierDefault
	}
	if chosenRT == "agy" {
		s.newOrchestrator = domain.NormalizeOrchestratorConfig(cfg.Orchestrator)
	} else {
		s.newOrchestrator = nil
	}
	s.newSlashMenu.manualOpen = false
	s.newSlashMenu.query = ""
	s.newSlashMenu.selected = 0
	s.newSlashMenu.lastFilterKey = ""
	s.reconcileSkillsForRuntime(&s.newSkills, s.newRuntime, activeProj.Path)
}

// resolveEffortOnModelSelect computes the target effort when switching to (rt, modelID)
// per Section 4.2 (R-30 / R-31 / R-32):
//   - No thinking levels -> EffortDefault (full-width "默认")
//   - ① Session × model memory (if supported by target model)
//   - ② Current effort (if concrete and supported by target model)
//   - ③ Model's DefaultEffort (explicit value if present, else EffortDefault)
func (s *desktop) resolveEffortOnModelSelect(memory map[string]domain.EffortLevel, rt, modelID string, current domain.EffortLevel) domain.EffortLevel {
	levels := s.pickerEffortsForModel(rt, modelID)
	if len(levels) == 0 {
		return domain.EffortDefault
	}
	if k := domain.ModelEffortKey(rt, modelID); k != "" && memory != nil {
		if mem, ok := memory[k]; ok {
			norm := domain.NormalizeEffortLevel(mem)
			if norm != domain.EffortDefault && slices.Contains(levels, norm) {
				return norm
			}
		}
	}
	if normCur := domain.NormalizeEffortLevel(current); normCur != domain.EffortDefault && slices.Contains(levels, normCur) {
		return normCur
	}
	if def := s.defaultEffortForModel(rt, modelID); def != domain.EffortDefault && slices.Contains(levels, def) {
		return def
	}
	return domain.EffortDefault
}

func (s *desktop) selectNewModel(rt, model string) {
	s.ensureSettingsInit()
	prevRT := s.newRuntime
	prevModel := s.effectiveModelID(prevRT, s.newModel, s.runtimeSettings.ConfigFor(prevRT).Model)
	prevResolvedEff := s.resolvedEffort(prevRT, prevModel, s.newEffort)
	if s.newModelEfforts == nil {
		s.newModelEfforts = make(map[string]domain.EffortLevel)
	}
	if pk := domain.ModelEffortKey(prevRT, prevModel); pk != "" {
		s.newModelEfforts[pk] = prevResolvedEff
	}

	s.newRuntime = rt
	s.newModel = strings.TrimSpace(model)
	s.prefs.LastRuntime = rt
	s.prefs.LastModel = s.newModel
	if prevRT != rt {
		cfg := s.runtimeSettings.ConfigFor(rt)
		s.newPermMode = domain.EffectiveMode("", cfg.Mode)
		if domain.RuntimeSupportsSpeed(rt) {
			s.newServiceTier = domain.NormalizeServiceTier(cfg.ServiceTier)
		} else {
			s.newServiceTier = domain.TierDefault
		}
		if rt == "agy" {
			s.newOrchestrator = domain.NormalizeOrchestratorConfig(cfg.Orchestrator)
		} else {
			s.newOrchestrator = nil
		}
		s.newSlashMenu.selected = 0
		s.newSlashMenu.lastFilterKey = ""
		s.reconcileSkillsForRuntime(&s.newSkills, rt, s.projectFor(s.project).Path)
	}
	effTargetModel := s.effectiveModelID(rt, s.newModel, s.runtimeSettings.ConfigFor(rt).Model)
	nextEff := s.resolveEffortOnModelSelect(s.newModelEfforts, rt, effTargetModel, prevResolvedEff)
	s.newEffort = nextEff
	if nk := domain.ModelEffortKey(rt, effTargetModel); nk != "" {
		s.newModelEfforts[nk] = nextEff
	}
	if m, ok := s.findModel(rt, s.newModel); ok {
		if s.newServiceTier != domain.TierDefault && !m.SupportsServiceTier(s.newServiceTier) {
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
	rts := domain.RegisteredRuntimes()
	out := make([]string, 0, len(rts))
	for _, desc := range rts {
		if s.probes[desc.ID].Available {
			out = append(out, desc.ID)
		}
	}
	return out
}

func runtimeName(id string) string {
	if desc, ok := domain.RuntimeByID(id); ok {
		return desc.Name
	}
	if strings.EqualFold(strings.TrimSpace(id), "opencode") {
		return "OpenCode"
	}
	return id
}

// orderedRuntimes returns all registered runtime IDs respecting user-configured AgentOrder,
// with newly registered runtimes appended in registry order.
func (s *desktop) orderedRuntimes() []string {
	reg := domain.RegisteredRuntimes()
	out := make([]string, 0, len(reg))
	seen := make(map[string]bool, len(reg))
	for _, id := range s.prefs.AgentOrder {
		norm := strings.ToLower(strings.TrimSpace(id))
		if norm != "" && domain.IsKnownRuntime(norm) && !seen[norm] {
			out = append(out, norm)
			seen[norm] = true
		}
	}
	for _, desc := range reg {
		if !seen[desc.ID] {
			out = append(out, desc.ID)
			seen[desc.ID] = true
		}
	}
	return out
}

func (s *desktop) isAgentPinned(id string) bool {
	norm := strings.ToLower(strings.TrimSpace(id))
	return slices.Contains(s.prefs.PinnedAgents, norm)
}

func (s *desktop) togglePinAgent(id string) {
	norm := strings.ToLower(strings.TrimSpace(id))
	if norm == "" {
		return
	}
	if idx := slices.Index(s.prefs.PinnedAgents, norm); idx >= 0 {
		s.prefs.PinnedAgents = slices.Delete(slices.Clone(s.prefs.PinnedAgents), idx, idx+1)
		return
	}
	s.prefs.PinnedAgents = append(slices.Clone(s.prefs.PinnedAgents), norm)
}

func (s *desktop) isAgentHidden(id string) bool {
	norm := strings.ToLower(strings.TrimSpace(id))
	return slices.Contains(s.prefs.HiddenAgents, norm)
}

func (s *desktop) setAgentHidden(id string, hidden bool) {
	norm := strings.ToLower(strings.TrimSpace(id))
	if norm == "" {
		return
	}
	idx := slices.Index(s.prefs.HiddenAgents, norm)
	if hidden {
		if idx < 0 {
			s.prefs.HiddenAgents = append(slices.Clone(s.prefs.HiddenAgents), norm)
		}
		return
	}
	if idx >= 0 {
		s.prefs.HiddenAgents = slices.Delete(slices.Clone(s.prefs.HiddenAgents), idx, idx+1)
	}
}

func (s *desktop) moveAgentOrder(id string, delta int) {
	order := s.orderedRuntimes()
	idx := slices.Index(order, strings.ToLower(strings.TrimSpace(id)))
	if idx < 0 {
		return
	}
	next := idx + delta
	if next < 0 || next >= len(order) {
		return
	}
	order[idx], order[next] = order[next], order[idx]
	s.prefs.AgentOrder = order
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
	atts := append([]domain.Attachment(nil), s.newAttachments...)
	skills := append([]domain.SkillInvocation(nil), s.newSkills...)
	if s.project == "" || (text == "" && len(atts) == 0 && len(skills) == 0) || len(s.newDraft) > app.MaxInput || s.newSending {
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
	titleFallback := proj.Name
	if text == "" && len(skills) > 0 {
		titleFallback = "$" + skills[0].Name
	} else if text == "" && len(atts) > 0 {
		titleFallback = s.tr("Attachment message")
	}
	title := deriveSessionTitle(text, titleFallback)
	rawText := text

	s.prefs.LastRuntime = rt
	s.prefs.LastModel = strings.TrimSpace(s.newModel)
	s.newModelPopOpen = false
	s.newEffortPopOpen = false
	s.quickSpeedMenuOpen = false
	s.newSpeedPopOpen = false
	s.newProjectMenuOpen = false
	s.newSlashMenu.manualOpen = false
	s.newSlashMenu.dismissedDraft = ""

	effMode := domain.EffectiveMode(s.newPermMode, cfg.Mode)
	var tier domain.ServiceTier
	if rt == "codex" {
		tier = domain.EffectiveServiceTier(s.newServiceTier, cfg.ServiceTier)
	}

	var orchCfg *domain.OrchestratorConfig
	if rt == "agy" {
		orchCfg = domain.EffectiveOrchestratorConfig(s.newOrchestrator, cfg.Orchestrator)
	}

	if s.writes == nil {
		// Headless/demo mode: create thread locally so UI tests can exercise the full flow.
		memCopy := maps.Clone(s.newModelEfforts)
		effM := s.effectiveModelID(rt, s.newModel, cfg.Model)
		if k := domain.ModelEffortKey(rt, effM); k != "" {
			if memCopy == nil {
				memCopy = make(map[string]domain.EffortLevel)
			}
			memCopy[k] = domain.NormalizeEffortLevel(s.newEffort)
		}
		created := domain.Thread{
			ID:             "thr-" + domain.ID()[:8],
			ProjectID:      s.project,
			Title:          title,
			Runtime:        rt,
			Model:          strings.TrimSpace(s.newModel),
			PermissionMode: effMode,
			Effort:         domain.NormalizeEffortLevel(s.newEffort),
			ModelEfforts:   memCopy,
			ServiceTier:    tier,
			Orchestrator:   orchCfg,
			Branch:         proj.Branch,
		}
		s.snapshot.Threads = append([]domain.Thread{created}, s.snapshot.Threads...)
		newRun := domain.Run{
			ID: "run-q-" + domain.ID()[:8], ThreadID: created.ID, Kind: "agent",
			State: domain.Queued, Input: rawText, CreatedAt: time.Now().UTC(),
			Attachments: atts, Skills: skills,
		}
		s.snapshot.Runs = append([]domain.Run{newRun}, s.snapshot.Runs...)
		s.newDraft = ""
		s.newAttachments = nil
		s.newSkills = nil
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
		PermissionMode: effMode,
		Effort:         domain.NormalizeEffortLevel(s.newEffort),
		ModelEfforts:   maps.Clone(s.newModelEfforts),
		ServiceTier:    tier,
		Orchestrator:   orchCfg,
	}, &t, func(err error) {
		if err != nil {
			s.newSending = false
			return
		}
		s.newDraft = ""
		s.newAttachments = nil
		s.newSkills = nil
		s.composingNew = false
		s.session(t.ID).timelineLoaded = true
		s.selectThread(t)
		if s.runtimeSettings.TitleGenerator.IsEnabled() && strings.TrimSpace(rawText) != "" {
			s.generateThreadTitle(t.ID, rawText, t.Title, false)
		}
		var sent domain.Run
		s.call("run.send", app.TextParams{ThreadID: t.ID, Text: rawText, Attachments: atts, Skills: skills}, &sent, func(sendErr error) {
			s.newSending = false
			if sendErr == nil {
				view := s.session(t.ID)
				view.markMessageSent(sent.ID)
				view.list.ScrollToEnd()
			}
		})
	})
}

func (s *desktop) setThreadMode(threadID string, mode domain.PermissionMode) {
	m := domain.NormalizePermissionMode(mode)
	s.updateThreadConfig(threadID, nil, nil, nil, &m, nil)
}

func (s *desktop) setThreadOrchestrator(threadID string, orch *domain.OrchestratorConfig) {
	if threadID == "" {
		return
	}
	clean := domain.NormalizeOrchestratorConfig(orch)
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			s.snapshot.Threads[i].Orchestrator = clean
			break
		}
	}
	if s.writes == nil {
		return
	}
	payload := clean
	if payload == nil {
		payload = &domain.OrchestratorConfig{}
	}
	s.call("thread.config", app.ThreadConfigParams{
		ThreadID:     threadID,
		Orchestrator: payload,
	}, nil, nil)
}

func (s *desktop) updateThreadConfig(threadID string, runtimeID *string, model *string, effort *domain.EffortLevel, mode *domain.PermissionMode, tier *domain.ServiceTier) {
	if threadID == "" {
		return
	}
	// Update local snapshot optimistically so switching agents, dragging sliders,
	// and picking models feels instantaneous.
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			previous := s.snapshot.Threads[i]
			prevEffModel := s.effectiveModelID(previous.Runtime, previous.Model, s.runtimeSettings.ConfigFor(previous.Runtime).Model)
			if pk := domain.ModelEffortKey(previous.Runtime, prevEffModel); pk != "" && previous.Effort != domain.EffortDefault {
				if s.snapshot.Threads[i].ModelEfforts == nil {
					s.snapshot.Threads[i].ModelEfforts = make(map[string]domain.EffortLevel)
				}
				if _, exists := s.snapshot.Threads[i].ModelEfforts[pk]; !exists {
					s.snapshot.Threads[i].ModelEfforts[pk] = domain.NormalizeEffortLevel(previous.Effort)
				}
			}
			if runtimeID != nil {
				nextRT := strings.ToLower(strings.TrimSpace(*runtimeID))
				if nextRT != "" && nextRT != s.snapshot.Threads[i].Runtime {
					prevRT := s.snapshot.Threads[i].Runtime
					if s.snapshot.Threads[i].RuntimeSessions == nil {
						s.snapshot.Threads[i].RuntimeSessions = make(map[string]string)
					}
					if s.snapshot.Threads[i].ProviderID != "" {
						s.snapshot.Threads[i].RuntimeSessions[prevRT] = s.snapshot.Threads[i].ProviderID
					}
					s.snapshot.Threads[i].Runtime = nextRT
					s.snapshot.Threads[i].ProviderID = s.snapshot.Threads[i].RuntimeSessions[nextRT]
					if model == nil {
						s.snapshot.Threads[i].Model = ""
					}
					if !domain.RuntimeSupportsSpeed(nextRT) && tier == nil {
						s.snapshot.Threads[i].ServiceTier = ""
					}
				}
			}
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
				if domain.RuntimeSupportsSpeed(s.snapshot.Threads[i].Runtime) {
					s.snapshot.Threads[i].ServiceTier = domain.NormalizeServiceTier(*tier)
				} else {
					s.snapshot.Threads[i].ServiceTier = ""
				}
			}
			current := &s.snapshot.Threads[i]
			if effort != nil || model != nil || runtimeID != nil {
				effM := s.effectiveModelID(current.Runtime, current.Model, s.runtimeSettings.ConfigFor(current.Runtime).Model)
				if nk := domain.ModelEffortKey(current.Runtime, effM); nk != "" {
					if current.ModelEfforts == nil {
						current.ModelEfforts = make(map[string]domain.EffortLevel)
					}
					current.ModelEfforts[nk] = domain.NormalizeEffortLevel(current.Effort)
				}
			}
			if current.Runtime != previous.Runtime || !strings.EqualFold(current.Model, previous.Model) {
				current.ContextWindow = 0
				current.ContextWindowSeq = s.threadTimelineSeq(threadID)
			}
			if current.Runtime != previous.Runtime {
				if v := s.sessions[threadID]; v != nil {
					v.slashMenu.selected = 0
					v.slashMenu.lastFilterKey = ""
					s.reconcileSkillsForRuntime(&v.skills, current.Runtime, current.Worktree)
				}
			}
			break
		}
	}
	if s.writes == nil {
		return
	}
	s.call("thread.config", app.ThreadConfigParams{
		ThreadID:       threadID,
		Runtime:        runtimeID,
		Model:          model,
		Effort:         effort,
		PermissionMode: mode,
		ServiceTier:    tier,
	}, nil, nil)
}

func (s *desktop) threadTimelineSeq(id string) int64 {
	seq := s.snapshot.CutoffSeq
	if view := s.sessions[id]; view != nil {
		for _, entry := range view.history {
			seq = max(seq, entry.Seq)
		}
	}
	return seq
}

func (s *desktop) setThreadContextWindow(t domain.Thread, choice domain.ContextWindowSelection) {
	apply := func(updated domain.Thread) {
		for i := range s.snapshot.Threads {
			current := &s.snapshot.Threads[i]
			if current.ID == t.ID && current.Runtime == t.Runtime && current.Model == t.Model &&
				current.ContextWindowSeq <= updated.ContextWindowSeq {
				current.Model = updated.Model
				current.ContextWindow = updated.ContextWindow
				current.ContextWindowSeq = updated.ContextWindowSeq
				break
			}
		}
	}
	if s.writes == nil {
		updated := t
		updated.ContextWindow = choice.Tokens
		updated.ContextWindowSeq = s.threadTimelineSeq(t.ID)
		apply(updated)
		return
	}
	var updated domain.Thread
	s.call("thread.config", app.ThreadConfigParams{ThreadID: t.ID, ContextWindow: &choice}, &updated, func(err error) {
		if err == nil {
			apply(updated)
		}
	})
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
		return domain.TierDefault
	}
	if strings.TrimSpace(string(t.ServiceTier)) != "" {
		return domain.NormalizeServiceTier(t.ServiceTier)
	}
	return domain.NormalizeServiceTier(s.runtimeSettings.ConfigFor("codex").ServiceTier)
}

func (s *desktop) ensureSettingsInit() {
	rts := domain.RegisteredRuntimes()
	if s.runtimeSettings.Runtimes == nil {
		s.runtimeSettings = domain.DefaultRuntimeSettings()
	}
	if s.settingsDraft.Runtimes == nil {
		s.settingsDraft = s.runtimeSettings.Clone()
	}
	if s.settingsEnvText == nil {
		s.settingsEnvText = make(map[string]string, len(rts))
		s.syncDraftEnvText()
	}
	if s.settingsRuntime == "" && len(rts) > 0 {
		s.settingsRuntime = rts[0].ID
	}
	if s.settingsDataDir == "" {
		s.settingsDataDir = s.client.DataDir
	}
	if s.installJobs == nil {
		s.installJobs = make(map[string]app.InstallJob)
	}
	if s.installOptions == nil {
		s.installOptions = make(map[string][]app.InstallOption, len(rts))
		for _, desc := range rts {
			s.installOptions[desc.ID] = app.InstallOptionsFor(desc.ID)
		}
	}
}

func (s *desktop) syncDraftEnvText() {
	rts := domain.RegisteredRuntimes()
	if s.settingsEnvText == nil {
		s.settingsEnvText = make(map[string]string, len(rts))
	}
	for _, desc := range rts {
		s.settingsEnvText[desc.ID] = agent.FormatEnvLines(s.settingsDraft.ConfigFor(desc.ID).Env)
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
	s.settingsPageAnim = settingsRevealAnim{}
	s.settingsSubAnim = settingsRevealAnim{}
	s.settingsQuotaEntered = time.Time{}
	s.settingsSaved = false
	s.settingsErr = ""
	s.settingsTitleModelPopOpen = false
	if s.connected {
		s.loadSettings()
		s.loadInstallStatus()
		if s.settingsTab == 4 {
			s.loadUsageStats()
		}
		if s.settingsTab == 1 || s.settingsTab == 4 || len(s.probes) == 0 {
			s.probe()
		}
	}
}

func (s *desktop) loadUsageStats() {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		var stats domain.UsageStats
		ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
		err := s.client.Call(ctx, "usage.stats", "", nil, &stats)
		cancel()
		if err != nil {
			return
		}
		s.post(func() {
			s.usageStats = stats
			s.usageStatsLoaded = true
		})
	}()
}

// openProjectSettings jumps straight into Settings -> Projects focused on projectID.
func (s *desktop) openProjectSettings(projectID string) {
	s.filterMenuOpen = false
	s.newProjectMenuOpen = false
	s.settingsProjectPopOpen = false
	s.settingsProjectIconPopOpen = false
	s.settingsProjectModelPopOpen = false
	s.settingsProjectEffortPopOpen = false
	s.settingsProjectWorkspaceMenu = false
	if projectID != "" {
		s.settingsProjectID = projectID
	} else if s.settingsProjectID == "" {
		if all := s.sortedAllProjects(); len(all) > 0 {
			s.settingsProjectID = all[0].ID
		}
	}
	s.settingsProjectNameID = ""
	s.openSettings(5, "")
}

// sortedVisibleProjects returns non-archived projects sorted pinned-first, then alphabetically.
func (s *desktop) sortedVisibleProjects() []domain.Project {
	out := make([]domain.Project, 0, len(s.snapshot.Projects))
	for _, pr := range s.snapshot.Projects {
		if !pr.Archived {
			out = append(out, pr)
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Pinned != out[j].Pinned {
			return out[i].Pinned
		}
		ni, nj := strings.ToLower(out[i].Name), strings.ToLower(out[j].Name)
		if ni != nj {
			return ni < nj
		}
		return out[i].Path < out[j].Path
	})
	return out
}

// sortedAllProjects returns active projects (pinned first, alphabetical) followed by archived projects.
func (s *desktop) sortedAllProjects() []domain.Project {
	active := s.sortedVisibleProjects()
	archived := make([]domain.Project, 0)
	for _, pr := range s.snapshot.Projects {
		if pr.Archived {
			archived = append(archived, pr)
		}
	}
	sort.SliceStable(archived, func(i, j int) bool {
		ni, nj := strings.ToLower(archived[i].Name), strings.ToLower(archived[j].Name)
		if ni != nj {
			return ni < nj
		}
		return archived[i].Path < archived[j].Path
	})
	return append(active, archived...)
}

// activeFilterProjectIDs returns the currently selected sidebar project filter IDs,
// skipping removed or archived projects and staying compatible with single-project s.filterProject.
func (s *desktop) activeFilterProjectIDs() []string {
	var raw []string
	if len(s.filterProjects) > 0 {
		raw = s.filterProjects
	} else if s.filterProject != "" {
		raw = []string{s.filterProject}
	}
	if len(raw) == 0 {
		return nil
	}
	out := make([]string, 0, len(raw))
	seen := make(map[string]bool, len(raw))
	for _, id := range raw {
		if id == "" || seen[id] {
			continue
		}
		pr := s.projectFor(id)
		if pr.ID == "" || pr.Archived {
			continue
		}
		seen[id] = true
		out = append(out, id)
	}
	return out
}

func (s *desktop) isProjectFiltered(projectID string) bool {
	return slices.Contains(s.activeFilterProjectIDs(), projectID)
}

func (s *desktop) setSingleProjectFilter(projectID string) {
	if projectID == "" {
		s.clearProjectFilter()
		return
	}
	s.filterProject = projectID
	s.filterProjects = []string{projectID}
}

func (s *desktop) toggleProjectFilterKey(projectID string) {
	if projectID == "" {
		return
	}
	cur := s.activeFilterProjectIDs()
	if idx := slices.Index(cur, projectID); idx >= 0 {
		cur = slices.Delete(cur, idx, idx+1)
	} else {
		cur = append(cur, projectID)
	}
	s.filterProjects = cur
	if len(cur) == 1 {
		s.filterProject = cur[0]
	} else {
		s.filterProject = ""
	}
}

func (s *desktop) clearProjectFilter() {
	s.filterProject = ""
	s.filterProjects = nil
}

func (s *desktop) updateProject(params app.ProjectUpdateParams) {
	if strings.TrimSpace(params.ProjectID) == "" {
		return
	}
	s.applyProjectUpdatedLocally(params)
	if s.writes == nil {
		return
	}
	var updated domain.Project
	s.call("project.update", params, &updated, func(err error) {
		if err == nil && updated.ID != "" {
			s.upsertProjectLocally(updated)
		}
	})
}

func (s *desktop) applyProjectUpdatedLocally(params app.ProjectUpdateParams) {
	for i := range s.snapshot.Projects {
		pr := &s.snapshot.Projects[i]
		if pr.ID != params.ProjectID {
			continue
		}
		if params.Name != nil {
			if name := strings.TrimSpace(*params.Name); name != "" {
				pr.Name = name
			}
		}
		if params.ResetIcon {
			pr.Icon = nil
		} else if params.Icon != nil {
			if params.Icon.IsZero() {
				pr.Icon = nil
			} else {
				ic := *params.Icon
				pr.Icon = &ic
			}
		}
		if params.Pinned != nil {
			pr.Pinned = *params.Pinned
		}
		if params.Archived != nil {
			pr.Archived = *params.Archived
			if pr.Archived {
				// Archived projects are removed from active sidebar filters.
				if s.filterProject == pr.ID {
					s.filterProject = ""
				}
				if len(s.filterProjects) > 0 {
					s.filterProjects = slices.DeleteFunc(slices.Clone(s.filterProjects), func(id string) bool {
						return id == pr.ID
					})
					if len(s.filterProjects) == 1 {
						s.filterProject = s.filterProjects[0]
					}
				}
			}
		}
		if params.ResetModelDefaults {
			pr.DefaultRuntime = ""
			pr.DefaultModel = ""
			pr.DefaultEffort = domain.EffortDefault
			pr.DefaultServiceTier = domain.TierDefault
		} else {
			if params.DefaultRuntime != nil {
				pr.DefaultRuntime = strings.ToLower(strings.TrimSpace(*params.DefaultRuntime))
			}
			if params.DefaultModel != nil {
				pr.DefaultModel = strings.TrimSpace(*params.DefaultModel)
			}
			if params.DefaultEffort != nil {
				pr.DefaultEffort = domain.NormalizeEffortLevel(*params.DefaultEffort)
			}
			if params.DefaultServiceTier != nil {
				pr.DefaultServiceTier = domain.NormalizeServiceTier(*params.DefaultServiceTier)
			}
		}
		if params.WorkspaceMode != nil {
			pr.WorkspaceMode = domain.NormalizeWorkspaceMode(*params.WorkspaceMode)
		}
		break
	}
}

func (s *desktop) isFavoriteModel(rt, modelID string) bool {
	if s.prefs.FavoriteModels == nil {
		return false
	}
	return s.prefs.FavoriteModels[strings.ToLower(strings.TrimSpace(rt))+":"+strings.ToLower(strings.TrimSpace(modelID))]
}

func (s *desktop) toggleFavoriteModel(rt, modelID string) {
	key := strings.ToLower(strings.TrimSpace(rt)) + ":" + strings.ToLower(strings.TrimSpace(modelID))
	if key == ":" {
		return
	}
	if s.prefs.FavoriteModels == nil {
		s.prefs.FavoriteModels = make(map[string]bool)
	}
	if s.prefs.FavoriteModels[key] {
		delete(s.prefs.FavoriteModels, key)
	} else {
		s.prefs.FavoriteModels[key] = true
	}
}

func (s *desktop) openFolderInOS(dirPath string) {
	p := strings.TrimSpace(dirPath)
	if p == "" {
		return
	}
	go func() {
		var cmd *exec.Cmd
		switch runtime.GOOS {
		case "darwin":
			cmd = exec.Command("open", p)
		case "windows":
			cmd = exec.Command("explorer", p)
		default:
			cmd = exec.Command("xdg-open", p)
		}
		_ = cmd.Start()
	}()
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
				s.probeForce()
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
						s.probeForce()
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
	s.startInstallAction(rt, method, s.probes != nil && s.probes[rt].Available)
}

func (s *desktop) startInstallAction(rt, method string, update bool) {
	s.ensureSettingsInit()
	s.installMethodMenu = false
	if s.installJobs[rt].State == app.InstallRunning {
		return
	}
	if method == "" {
		method = "official"
	}
	actionName := "install"
	msg := "Installing…"
	if update {
		actionName = "update"
		msg = "Updating…"
	}
	s.installJobs[rt] = app.InstallJob{
		Runtime:   rt,
		Method:    method,
		Action:    actionName,
		State:     app.InstallRunning,
		Message:   msg,
		StartedAt: time.Now().UTC(),
	}
	if s.writes == nil {
		return
	}
	var job app.InstallJob
	s.call("runtime.install", app.InstallParams{Runtime: rt, Method: method, Update: update}, &job, func(err error) {
		if err != nil {
			s.installJobs[rt] = app.InstallJob{
				Runtime: rt,
				Method:  method,
				Action:  actionName,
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
			} else {
				s.settingsDraft.TitleGenerator = s.runtimeSettings.TitleGenerator
			}
		})
	}()
}

func (s *desktop) draftSettingsForSave() (domain.RuntimeSettings, error) {
	s.ensureSettingsInit()
	out := s.settingsDraft.Clone()
	for _, desc := range domain.RegisteredRuntimes() {
		rt := desc.ID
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
	for _, desc := range domain.RegisteredRuntimes() {
		rt := desc.ID
		a := s.runtimeSettings.ConfigFor(rt)
		b := s.settingsDraft.ConfigFor(rt)
		if strings.TrimSpace(a.Executable) != strings.TrimSpace(b.Executable) ||
			domain.NormalizePermissionMode(a.Mode) != domain.NormalizePermissionMode(b.Mode) ||
			domain.NormalizeEffortLevel(a.Effort) != domain.NormalizeEffortLevel(b.Effort) ||
			strings.TrimSpace(a.Model) != strings.TrimSpace(b.Model) ||
			!reflect.DeepEqual(a.Orchestrator, b.Orchestrator) ||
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

func (s *desktop) saveTitleGeneratorSettings(cfg domain.TitleGeneratorConfig) {
	s.ensureSettingsInit()
	cleanCfg := domain.NormalizeTitleGeneratorConfig(cfg)
	s.runtimeSettings.TitleGenerator = cleanCfg
	s.settingsDraft.TitleGenerator = cleanCfg
	if s.writes == nil {
		return
	}
	next := s.runtimeSettings.Clone()
	var state app.SettingsState
	s.callQuiet("settings.save", next, &state, func(err error) {
		if err != nil {
			s.notice = err.Error()
			return
		}
		s.runtimeSettings.TitleGenerator = state.Settings.TitleGenerator
		s.settingsDraft.TitleGenerator = state.Settings.TitleGenerator
	})
}

func (s *desktop) generateThreadTitle(threadID, prompt, expectedTitle string, force bool) {
	if threadID == "" {
		return
	}
	if s.titleGenInFlight == nil {
		s.titleGenInFlight = make(map[string]bool)
	}
	if s.titleGenInFlight[threadID] {
		return
	}
	if s.writes == nil || s.ctx == nil {
		return
	}
	s.titleGenInFlight[threadID] = true
	params := app.GenerateTitleParams{
		ThreadID:      threadID,
		Prompt:        prompt,
		ExpectedTitle: expectedTitle,
		Force:         force,
	}
	go func() {
		var updated domain.Thread
		ctx, cancel := context.WithTimeout(s.ctx, 40*time.Second)
		err := s.client.Call(ctx, "thread.generate_title", "", params, &updated)
		cancel()
		s.post(func() {
			delete(s.titleGenInFlight, threadID)
			if err != nil {
				if force {
					s.notice = err.Error()
				}
				return
			}
			if updated.ID != "" && strings.TrimSpace(updated.Title) != "" {
				for i := range s.snapshot.Threads {
					if s.snapshot.Threads[i].ID == updated.ID {
						s.snapshot.Threads[i].Title = updated.Title
						break
					}
				}
			}
			s.wake()
		})
	}()
}

func (s *desktop) resetRuntimeDraft(rt string) {
	s.ensureSettingsInit()
	s.settingsDraft.Runtimes[rt] = domain.RuntimeConfig{Mode: domain.DefaultPermissionMode}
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

func (s *desktop) isProbingRuntime(rt string) bool {
	if s.probingRT != nil && s.probingRT[rt] {
		return true
	}
	return s.probing && len(s.probingRT) == 0
}

const (
	quotaAutoRefreshInterval = 2 * time.Minute
	quotaTurnRefreshCooldown = 15 * time.Second
)

func (s *desktop) quotaRefreshLoop() {
	if s.ctx == nil {
		return
	}
	ticker := time.NewTicker(quotaAutoRefreshInterval)
	defer ticker.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-ticker.C:
			if s.closing.Load() {
				return
			}
			s.post(func() {
				if s.connected && !s.closing.Load() {
					s.probe()
				}
			})
		}
	}
}

func (s *desktop) refreshQuotaAfterRun(threadID string) {
	if !s.connected || s.closing.Load() || s.ctx == nil {
		return
	}
	rt := ""
	for _, th := range s.snapshot.Threads {
		if th.ID == threadID {
			rt = strings.ToLower(strings.TrimSpace(th.Runtime))
			break
		}
	}
	if rt == "" {
		return
	}
	if s.lastTurnQuotaProbe == nil {
		s.lastTurnQuotaProbe = make(map[string]time.Time)
	}
	now := time.Now()
	if prev, ok := s.lastTurnQuotaProbe[rt]; ok && now.Sub(prev) < quotaTurnRefreshCooldown {
		return
	}
	s.lastTurnQuotaProbe[rt] = now
	s.probeRuntimesWith([]string{rt}, true)
}

func (s *desktop) probe() {
	s.probeWith(false)
}

func (s *desktop) probeForce() {
	s.probeWith(true)
}

func (s *desktop) probeWith(force bool) {
	rts := domain.RegisteredRuntimes()
	ids := make([]string, 0, len(rts))
	for _, desc := range rts {
		ids = append(ids, desc.ID)
	}
	s.probeRuntimesWith(ids, force)
}

func (s *desktop) probeRuntimesWith(runtimeIDs []string, force bool) {
	if s.ctx == nil || len(runtimeIDs) == 0 {
		return
	}
	rts := domain.RegisteredRuntimes()
	if s.probes == nil {
		s.probes = make(map[string]agent.Info, len(rts))
	}
	if s.probingRT == nil {
		s.probingRT = make(map[string]bool, len(rts))
	}
	// If local UI cache wasn't populated yet, hydrate immediately from the daemon's cached catalog
	// (<1ms) while live per-runtime probes refresh silently in the background.
	if !force && len(s.probes) == 0 {
		go func() {
			var cached map[string]agent.Info
			if err := s.client.Call(s.ctx, "probe", "", app.ProbeParams{CachedOnly: true}, &cached); err == nil && len(cached) > 0 {
				s.post(func() {
					if s.probes == nil {
						s.probes = make(map[string]agent.Info, len(rts))
					}
					for k, v := range cached {
						if cur, exists := s.probes[k]; !exists || len(cur.Models) == 0 {
							s.probes[k] = v
						}
					}
					s.runtimeCmdProbeGen++
				})
			}
		}()
	}
	launched := false
	for _, rt := range runtimeIDs {
		rt := rt
		if rt == "" || s.probingRT[rt] {
			continue
		}
		s.probingRT[rt] = true
		launched = true
		go func() {
			var data map[string]agent.Info
			err := s.client.Call(s.ctx, "probe", "", app.ProbeParams{Runtime: rt, Force: force}, &data)
			s.post(func() {
				delete(s.probingRT, rt)
				s.probing = len(s.probingRT) > 0
				if err == nil {
					if s.probes == nil {
						s.probes = make(map[string]agent.Info, len(rts))
					}
					for k, v := range data {
						s.probes[k] = v
					}
					s.runtimeCmdProbeGen++
					// If composer is open and waiting on real models (or holding a stale non-existent LastModel),
					// hydrate it with the provider's real default model.
					if info, ok := data[rt]; ok && len(info.Models) > 0 {
						if s.composingNew && s.newRuntime == rt {
							staleLast := s.newModel != "" && s.newModel == s.prefs.LastModel && !s.hasLiveModel(rt, s.newModel)
							if s.newModel == "" || staleLast {
								if cfgModel := strings.TrimSpace(s.runtimeSettings.ConfigFor(rt).Model); cfgModel != "" {
									s.newModel = cfgModel
								} else if def, ok := s.defaultModelFor(rt); ok {
									s.newModel = def.ID
								}
							}
						}
					}
				}
			})
		}()
	}
	if launched {
		s.probing = true
	}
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
	s.prefs.Sidebar = clampSidebarWidth(s.prefs.Sidebar)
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
