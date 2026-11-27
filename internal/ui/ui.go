package ui

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"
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
	UIFont                       string
	CodeFont                     string
	ChatFontSize                 int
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
		a.UIFont == b.UIFont &&
		a.CodeFont == b.CodeFont &&
		a.ChatFontSize == b.ChatFontSize &&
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
	composerInputRect     ui.Rect
	seenQueuedRuns        map[string]time.Time
	promotedRunIDs        map[string]bool
	queuePromotions       map[string]*queuePromoteAnim
	knownQueuePromoted    map[string]struct{}
	attachments           []domain.Attachment
	skills                []domain.SkillInvocation
	slashMenu             slashMenuState
	list                  ui.ListState
	timelineScroll        ui.ScrollState
	lastTimelineY         float32
	listPinnedEnd         bool
	listLastH             float32
	scrollUntil           time.Time
	timelineCount         int
	history               []domain.Entry
	timelineLoaded        bool
	snapStreamOnEnter     bool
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
	turnChangesReveal     map[string]*turnChangesRevealAnim
	disclosureAnims       map[string]*disclosureAnim
	liveSegGrace          map[string]time.Time
	liveSegGraceActive    map[string]bool
	liveReasonGrace       map[string]time.Time
	liveReasonGraceActive map[string]bool
	liveToolBarSnap       map[string]liveToolBarSnapshot
	toolSettleAnims       map[string]*toolBarSettleAnim
	liveTailSeenAt        map[string]time.Time
	liveTailAppear        map[string]time.Time
	liveTailVerb          map[string]string
	segInheritedTail      map[string]string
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
	mdPreview                                  bool
	mdPreviewPath                              string
	terminal                                   *terminal.Terminal
	terminalThemeKey                           string
	terminalFontKey                            string
	attachment, terminalIssue                  string
	terminalBusy                               bool
	browser                                    browserView
	gh                                         ghPanelState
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
	windowStateInit              bool
	windowHidden                 bool
	windowFocused                bool
	lastViewFrameAt              time.Time
	lastViewWallAt               time.Time
	bgResumeSnap                 bool
	bgStalledUpdates             int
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
	parsedToolCache              map[string]cachedParsedTool
	mdStreamStates               map[string]*chatMarkdownStreamState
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
	topToast                     topToastState
	settingsOutsidePressed       bool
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
	settingsUIFontPopOpen        bool
	settingsUIFontQuery          string
	settingsUIFontList           ui.ListState
	settingsCodeFontPopOpen      bool
	settingsCodeFontQuery        string
	settingsCodeFontList         ui.ListState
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
	computer                     computerUIState
	relay                        relayUIState
	cliTerm                      cliSettingsUIState
	workbench                    workbenchUIState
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
	composerAttAnims             map[string]*attStripAnim
	runtimeCommands              map[string][]domain.AgentCommand
	runtimeCmdFetching           map[string]bool
	runtimeCmdProbeGen           int
	newDraftFocus                bool
	newComposerInputRect         ui.Rect
	newSending                   bool
	newModel                     string
	newRuntime                   string
	newEffort                    domain.EffortLevel
	newModelEfforts              map[string]domain.EffortLevel
	newServiceTier               domain.ServiceTier
	newOrchestrator              *domain.OrchestratorConfig
	newPermMode                  domain.PermissionMode
	newPermMenuOpen              bool
	newWorkspaceMode             domain.WorkspaceMode
	newWorkspaceMenuOpen         bool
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
	coldStartProbed              bool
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
	wsOpenTabs                   []int
	wsTabScroll                  ui.ScrollState
	wsPrevPage                   int
	wsExpanded                   bool
	narrowPage                   int
	narrowSidebarDrawerOpen      bool
	wsDragActive                 bool
	wsDragMoved                  bool
	wsDragRawMainW               float32
	termSplitLive                float32
	termSplitLastClamped         float32
	termSplitActive              bool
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
	if s.prefs.Main <= 0 {
		s.prefs.Main = 62
	}
	s.prefs.Main = clampF32(s.prefs.Main, 10, 95)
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
		s.attachWindowLifecycleTracking()
		s.win.OnClosed(func() { mygo.App.Quit() })
		go s.writeLoop()
		go s.watch()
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
	s.closeWorkbenchWebViews()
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
		s.pushWarningToast(s.tr("Too many pending actions. Try again shortly."))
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
	var dirty []string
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
			dirty = nil
			s.post(func() {
				if s.wasDisconnected {
					s.reconnectedUntil = time.Now().Add(2 * time.Second)
				}
				s.starting, s.connected, s.wasDisconnected, s.disconnectDismissed = false, true, false, false
				s.notice = ""
				s.loadSettings()
				s.loadInstallStatus()
				if !s.coldStartProbed {
					s.coldStartProbed = true
					s.probeColdStart()
				} else {
					s.probe()
				}
			})
		}
		id := s.target.Load().(string)
		reqParams := app.ThreadParams{ThreadID: id, ExtraThreads: dirty}
		dirty = nil
		var snap domain.Snapshot
		if err := s.client.Call(s.ctx, "snapshot", "", reqParams, &snap); err != nil {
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
		var ok bool
		ok, dirty = s.follow(id, snap.CutoffSeq)
		if !ok {
			attached = false
			dirty = nil
		}
	}
}

func (s *desktop) follow(id string, seq int64) (bool, []string) {
	for s.target.Load().(string) == id && s.ctx.Err() == nil {
		select {
		case <-s.changes:
			return true, nil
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
				return true, nil
			}
			s.post(func() {
				s.connected = false
				s.wasDisconnected = true
				s.disconnectDismissed = false
				s.reconnectedUntil = time.Time{}
			})
			return false, nil
		}
		var dirty []string
		dirtySeen := make(map[string]struct{}, 4)
		for _, e := range events {
			if e.ThreadID != "" && e.ThreadID != id {
				if _, exists := dirtySeen[e.ThreadID]; !exists {
					dirtySeen[e.ThreadID] = struct{}{}
					dirty = append(dirty, e.ThreadID)
				}
			}
			if e.ThreadID == id && (e.Kind == "RunFinished" || e.Kind == "FileSaved") {
				s.post(func() {
					if s.selected == id && s.page == 1 {
						s.loadChanges(false)
					}
				})
			}
			if e.Kind == "QuotaUpdated" {
				rt := strings.ToLower(strings.TrimSpace(e.Source))
				s.post(func() {
					s.hydrateCachedQuota(rt)
				})
			}
			if e.Kind == "RunFinished" && e.ThreadID != "" {
				tid := e.ThreadID
				s.post(func() {
					s.hydrateCachedQuotaForThread(tid)
				})
			}
		}
		if len(events) > 0 {
			live := false
			toolUpdateOnly := true
			fgEvent := false
			bgPriority := false
			for _, e := range events {
				if e.ThreadID == "" || e.ThreadID == id {
					fgEvent = true
				} else {
					switch e.Kind {
					case "RunFinished", "RunStarted", "RunDispatching", "ApprovalRequested", "ApprovalDecided", "ApprovalResolved":
						bgPriority = true
					}
				}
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
			case !fgEvent && !bgPriority:
				// Pace background-only streaming snapshots at ~16Hz so background sessions stay
				// continuously up to date without competing with foreground 60Hz frame work.
				_ = s.wait(60 * time.Millisecond)
			case toolUpdateOnly && live:
				// Throttle high-frequency ToolUpdated output streaming to 10Hz (tool-calls-v3 §2 / §7.1 #4).
				_ = s.wait(100 * time.Millisecond)
			case live:
				_ = s.wait(8 * time.Millisecond)
			default:
				_ = s.wait(18 * time.Millisecond)
			}
			return true, dirty
		}
	}
	return true, nil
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
		s.applyBackgroundTimelines(snap)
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
		if s.isBackgroundFrameStalled(time.Now()) {
			s.bgStalledUpdates++
			s.syncBackgroundSnapshot(t.ID, view)
		}
		if !wasLoaded {
			s.triggerContentReveal(s.sessionSwitchDir)
		}
	}
	s.applyBackgroundTimelines(snap)
}

func (s *desktop) threadApprovals(threadID string) []domain.Approval {
	if threadID == "" || len(s.snapshot.Approvals) == 0 {
		return nil
	}
	var out []domain.Approval
	for _, a := range s.snapshot.Approvals {
		if a.ThreadID == threadID && a.Decision == "" {
			out = append(out, a)
		}
	}
	return out
}

func (s *desktop) applyBackgroundTimelines(snap domain.Snapshot) {
	if len(snap.ExtraTimelines) == 0 {
		return
	}
	for bgID, tl := range snap.ExtraTimelines {
		if bgID == "" || bgID == s.selected {
			continue
		}
		s.applyBackgroundThreadTimeline(bgID, tl)
	}
}

func (s *desktop) applyBackgroundThreadTimeline(threadID string, tl domain.ThreadTimeline) {
	view := s.session(threadID)
	if len(view.history) > 0 {
		present := make(map[string]struct{}, len(tl.Entries))
		for _, e := range tl.Entries {
			present[e.ID] = struct{}{}
		}
		minSeq := int64(0)
		if len(tl.Entries) > 0 {
			minSeq = tl.Entries[0].Seq
		}
		view.history = slices.DeleteFunc(view.history, func(e domain.Entry) bool {
			if e.Kind != "handoff" || e.Status != "pending" {
				return false
			}
			if tl.HasOlder && e.Seq < minSeq {
				return false
			}
			_, ok := present[e.ID]
			return !ok
		})
	}
	view.merge(tl.Entries, tl.HasOlder)
	view.timelineLoaded = true
	view.loadingSince = time.Time{}
	view.historySeeded = true
	if len(tl.Entries) > 0 {
		view.snapStreamOnEnter = true
	}
	// Track still-running runs as live-observed so switching back to this session
	// continues silky live streaming/settle animations for subsequent tokens and steps.
	for _, r := range s.snapshot.Runs {
		if r.ThreadID == threadID && (r.State == domain.Running || r.State == domain.Dispatching) {
			if view.seenLiveRuns == nil {
				view.seenLiveRuns = make(map[string]bool, 4)
			}
			view.seenLiveRuns[r.ID] = true
		}
	}
	s.syncBackgroundSnapshot(threadID, view)
}

const backgroundFrameStallThreshold = 400 * time.Millisecond

func (s *desktop) attachWindowLifecycleTracking() {
	if s.win == nil {
		return
	}
	s.windowStateInit = true
	s.windowFocused = true
	s.windowHidden = s.win.IsMinimized()
	s.win.OnFocus(func() { s.onWindowFocused() })
	s.win.OnBlur(func() {
		s.windowStateInit = true
		s.windowFocused = false
	})
	s.win.OnMinimize(func() {
		s.windowStateInit = true
		s.windowHidden = true
	})
	s.win.OnRestore(func() { s.onWindowRestored() })
}

func (s *desktop) onWindowFocused() {
	s.windowStateInit = true
	s.windowFocused = true
	if s.win != nil {
		s.windowHidden = s.win.IsMinimized()
	}
	if !s.windowHidden && s.shouldSnapOnResume(time.Now()) {
		s.bgResumeSnap = true
	}
	if s.win != nil {
		s.win.Invalidate()
	}
}

func (s *desktop) onWindowRestored() {
	s.windowStateInit = true
	s.windowHidden = false
	s.bgResumeSnap = true
	if s.win != nil {
		s.win.Invalidate()
	}
}

func (s *desktop) isBackgroundFrameStalled(wallNow time.Time) bool {
	if s.windowHidden {
		return true
	}
	if s.windowStateInit && !s.windowFocused && !s.lastViewWallAt.IsZero() && wallNow.Sub(s.lastViewWallAt) >= backgroundFrameStallThreshold {
		return true
	}
	return false
}

func (s *desktop) shouldSnapOnResume(wallNow time.Time) bool {
	if s.bgStalledUpdates > 0 {
		return true
	}
	return !s.lastViewWallAt.IsZero() && wallNow.Sub(s.lastViewWallAt) >= backgroundFrameStallThreshold
}

func (s *desktop) beginViewFrame(c *ui.Context) {
	now := c.Now()
	hidden := c.WindowHidden()
	active := c.WindowActive()
	wasHidden := s.windowHidden
	wasFocused := s.windowFocused
	inited := s.windowStateInit

	s.windowStateInit = true
	s.windowHidden = hidden
	s.windowFocused = active

	var frameGap time.Duration
	if !s.lastViewFrameAt.IsZero() {
		frameGap = now.Sub(s.lastViewFrameAt)
	}
	wokeFromHidden := wasHidden && !hidden
	wokeFromUnfocusedStall := inited && !wasFocused && active &&
		(s.bgStalledUpdates > 0 || frameGap >= backgroundFrameStallThreshold)
	// While unfocused & occluded (e.g. Windows DWM 1-FPS DXGI wait behind a maximized window),
	// snap each throttled tick straight to current state instead of accumulating catch-up backlog.
	occludedTick := inited && !active && !hidden && frameGap >= backgroundFrameStallThreshold

	if wokeFromHidden || wokeFromUnfocusedStall || occludedTick {
		s.bgResumeSnap = true
	}
	if !hidden {
		s.lastViewFrameAt = now
		s.lastViewWallAt = time.Now()
		s.bgStalledUpdates = 0
	}
}

func (s *desktop) endViewFrame() {
	if !s.windowHidden {
		s.bgResumeSnap = false
		if v := s.sessions[s.selected]; v != nil {
			v.snapStreamOnEnter = false
		}
	}
}

// syncBackgroundSnapshot keeps session arrival/settle state current while the UI frame
// loop is paused (minimized/hidden) or occluded in the background, so returning to focus
// immediately shows the up-to-date conversation with zero stale catch-up animations.
func (s *desktop) syncBackgroundSnapshot(threadID string, v *sessionView) {
	if v == nil || !v.historySeeded {
		return
	}
	if v.knownEntries == nil {
		v.knownEntries = make(map[string]struct{}, max(len(v.history), 16))
	}
	if s.msgAppear == nil {
		s.msgAppear = make(map[string]time.Time, 64)
	}
	completedRuns := make(map[string]struct{}, 4)
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != threadID {
			continue
		}
		if r.State == domain.Completed {
			completedRuns[r.ID] = struct{}{}
			if v.turnSettle == nil {
				v.turnSettle = make(map[string]*runSettleState, 8)
			}
			v.turnSettle[r.ID] = &runSettleState{
				runID:    r.ID,
				phase:    settleDone,
				progress: 1,
			}
			if v.turnChangesReveal == nil {
				v.turnChangesReveal = make(map[string]*turnChangesRevealAnim, 8)
			}
			v.turnChangesReveal["turn-changes/"+r.ID] = &turnChangesRevealAnim{
				phase:    changesDone,
				progress: 1,
			}
		}
	}
	for _, e := range v.history {
		if _, seen := v.knownEntries[e.ID]; !seen {
			v.knownEntries[e.ID] = struct{}{}
			delete(v.liveArrived, e.ID)
			delete(v.entryRevealing, e.ID)
			if _, ok := s.msgAppear[e.ID]; !ok {
				s.msgAppear[e.ID] = time.Time{}
			}
			if _, ok := s.msgAppear[e.ID+"/think"]; !ok {
				s.msgAppear[e.ID+"/think"] = time.Time{}
			}
			if _, ok := s.msgAppear["tool-appear/"+e.ID]; !ok {
				s.msgAppear["tool-appear/"+e.ID] = time.Time{}
			}
		}
		if _, done := completedRuns[e.RunID]; done {
			delete(v.liveArrived, e.ID)
			delete(v.entryRevealing, e.ID)
		}
	}
	clear(v.liveToolBarSnap)
	clear(v.toolSettleAnims)
	clear(v.liveTailSeenAt)
	clear(v.liveTailAppear)
	clear(v.liveTailVerb)
	clear(v.segInheritedTail)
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
	s.wsExpanded = false
	s.prefs.ShowChecks = false
	s.imageViewer.open = false
	s.panelResetAnim = true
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
