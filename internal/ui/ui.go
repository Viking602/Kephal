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
	_ "github.com/egoist/mygo/locales/zh-Hans"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/buildinfo"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/workspace"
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
	TerminalAppearance           terminalAppearancePrefs `json:",omitzero"`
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
	Wallpaper                    string
	WallpaperBlur                *int
	WallpaperTextClarity         *int
	WallpaperFit                 string
	CustomWallpapers             []string
	FavoriteModels               map[string]bool
	PinnedAgents                 []string
	HiddenAgents                 []string
	AgentOrder                   []string
	LastRuntime, LastModel       string
	WindowWidth, WindowHeight    int
	WindowMaximized              bool
	WindowCustomSize             bool
	Project                      string `json:",omitempty"`
	CLIMode                      bool   `json:",omitempty"`
	ActiveCLIBlockID             string `json:",omitempty"`
	WorkspaceTabs                []int  `json:",omitempty"`
	WorkspacePage                int    `json:",omitempty"`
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

func (p prefs) wallpaperBlur() int {
	if p.WallpaperBlur == nil {
		return defaultWallpaperBlur
	}
	return clampWallpaperBlur(*p.WallpaperBlur)
}

func (p *prefs) setWallpaperBlur(v int) {
	clamped := clampWallpaperBlur(v)
	p.WallpaperBlur = &clamped
}

func (p prefs) wallpaperTextClarity() int {
	if p.WallpaperTextClarity == nil {
		return defaultWallpaperTextClarity
	}
	return clampWallpaperTextClarity(*p.WallpaperTextClarity)
}

func (p *prefs) setWallpaperTextClarity(v int) {
	clamped := clampWallpaperTextClarity(v)
	p.WallpaperTextClarity = &clamped
}

func (p prefs) wallpaperFit() string {
	return normalizeWallpaperFit(p.WallpaperFit)
}

func (p prefs) hasWallpaper() bool {
	return strings.TrimSpace(p.Wallpaper) != ""
}

func clonePrefs(p prefs) prefs {
	if p.GlassTransparency != nil {
		v := clampGlassTransparency(*p.GlassTransparency)
		p.GlassTransparency = &v
	}
	if p.WallpaperBlur != nil {
		v := clampWallpaperBlur(*p.WallpaperBlur)
		p.WallpaperBlur = &v
	}
	if p.WallpaperTextClarity != nil {
		v := clampWallpaperTextClarity(*p.WallpaperTextClarity)
		p.WallpaperTextClarity = &v
	}
	p.CustomWallpapers = slices.Clone(p.CustomWallpapers)
	p.Settled = maps.Clone(p.Settled)
	p.FavoriteModels = maps.Clone(p.FavoriteModels)
	p.PinnedAgents = slices.Clone(p.PinnedAgents)
	p.HiddenAgents = slices.Clone(p.HiddenAgents)
	p.AgentOrder = slices.Clone(p.AgentOrder)
	p.WorkspaceTabs = slices.Clone(p.WorkspaceTabs)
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
		a.TerminalAppearance == b.TerminalAppearance &&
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
		a.Wallpaper == b.Wallpaper &&
		a.wallpaperBlur() == b.wallpaperBlur() &&
		a.wallpaperTextClarity() == b.wallpaperTextClarity() &&
		a.wallpaperFit() == b.wallpaperFit() &&
		a.LastRuntime == b.LastRuntime &&
		a.LastModel == b.LastModel &&
		a.WindowWidth == b.WindowWidth &&
		a.WindowHeight == b.WindowHeight &&
		a.WindowMaximized == b.WindowMaximized &&
		a.WindowCustomSize == b.WindowCustomSize &&
		a.Project == b.Project &&
		a.CLIMode == b.CLIMode &&
		a.ActiveCLIBlockID == b.ActiveCLIBlockID &&
		a.WorkspacePage == b.WorkspacePage &&
		slices.Equal(a.WorkspaceTabs, b.WorkspaceTabs) &&
		slices.Equal(a.CustomWallpapers, b.CustomWallpapers) &&
		maps.Equal(a.Settled, b.Settled) &&
		maps.Equal(a.FavoriteModels, b.FavoriteModels) &&
		slices.Equal(a.PinnedAgents, b.PinnedAgents) &&
		slices.Equal(a.HiddenAgents, b.HiddenAgents) &&
		slices.Equal(a.AgentOrder, b.AgentOrder)
}

type chatQuoteAnnotation struct {
	ID        string
	SourceKey string
	Quote     string
	Note      string
	AnchorX   float32
	AnchorY   float32
}

type sessionView struct {
	draft, savedDraft        string
	loadedDraft              bool
	editingDraft             bool
	sending                  bool
	sentMessage              messageLaunch
	composerInputRect        ui.Rect
	seenQueuedRuns           map[string]time.Time
	promotedRunIDs           map[string]bool
	queuePromotions          map[string]*queuePromoteAnim
	knownQueuePromoted       map[string]struct{}
	attachments              []domain.Attachment
	skills                   []domain.SkillInvocation
	delegations              []domain.AgentMention
	savedDelegations         []domain.AgentMention
	delegationsGen           uint64
	slashMenu                slashMenuState
	agentMentionMenu         agentMentionMenuState
	annotations              []chatQuoteAnnotation
	annotationsGen           uint64
	annotationsPopOpen       bool
	annotationsFocusComposer bool
	activeAnnotationPinID    string
	rx                       *sessionSignals
	timelineScroll           *ui.ScrollState
	lastTimelineY            float32
	listPinnedEnd            bool
	listLastH                float32
	scrollUntil              time.Time
	timelineCount            int
	history                  []domain.Entry
	historyRevision          uint64
	historyIndex             map[string]int
	historyIndexRevision     uint64
	streamBase               uint64
	streamRevision           uint64
	streamPositions          []int
	usageRevision            uint64
	timelineLoaded           bool
	snapStreamOnEnter        bool
	loadingSince             time.Time
	older                    bool
	paged                    bool
	fetching                 bool
	fetchingSince            time.Time
	olderReveal              olderHistoryReveal
	expanded                 map[string]bool
	seenLiveRuns             map[string]bool
	seenLiveReasoning        map[string]bool
	streamedRuns             map[string]bool
	historySeeded            bool
	arrivalsRevision         uint64
	knownEntries             map[string]struct{}
	liveArrived              map[string]bool
	entryRevealing           map[string]bool
	turnSettle               map[string]*runSettleState
	turnChangesReveal        map[string]*turnChangesRevealAnim
	disclosureAnims          map[string]*disclosureAnim
	liveSegGrace             map[string]time.Time
	liveSegGraceActive       map[string]bool
	liveReasonGrace          map[string]time.Time
	liveReasonGraceActive    map[string]bool
	liveToolBarSnap          map[string]liveToolBarSnapshot
	toolSettleAnims          map[string]*toolBarSettleAnim
	liveStepSnap             map[string]liveStepSnapshot
	stepSettleAnims          map[string]*stepSettleAnim
	liveTailSeenAt           map[string]time.Time
	liveTailAppear           map[string]liveTailAppearance
	liveTailVerb             map[string]string
	segInheritedTail         map[string]string
	queueCollapsed           bool
	editingQueueID           string
	editingQueueDraft        string
	planCapsuleOpen          bool
	planCache                sessionPlanCache
	planDismissedID          string
	dismissedAsyncAsks       map[string]bool
	asyncAsks                []domain.Entry
	asyncAsksRevision        uint64
	asyncAsksHistoryLen      int
	telemetry                sessionTelemetryCache
	subagents                *sessionSubagentIndex
	timelineCache            timelineCache
}

func shortcut(key string) string {
	if ui.Cmd == ui.Super {
		return "⌘" + key
	}
	return "Ctrl+" + key
}

type panelView struct {
	rx                                         *panelSignals
	dir                                        string
	fileFilter                                 string
	files                                      []workspace.FileNode
	changes                                    []workspace.Change
	file                                       workspace.File
	edit                                       *editor.State
	diff                                       *editor.DiffState
	diffPath, issue                            string
	diffErr                                    error
	diffRequest, changesRequest                uint64
	cancelDiff                                 context.CancelFunc
	changesDirty                               bool
	check                                      string
	busy                                       bool
	loaded, saving, listingChanges, binaryDiff bool
	fileScroll, changeScroll                   *ui.ScrollState
	requestFile                                string
	mdPreview                                  bool
	mdPreviewPath                              string
	terminal                                   *nativeTerminalView
	terminalIssue                              string
	terminalBusy                               bool
	terminalAttachment                         string
	terminalClosing, terminalOpenAfterClose    bool
	terminalCloseGeneration                    uint64
	terminalChecking                           bool
	browser                                    browserView
	gh                                         ghPanelState
	gitLog                                     gitLogPanelState
}

type desktop struct {
	rx *desktopSignals

	// msgAppear notes when each assistant message was first seen streaming (zero time:
	// first seen already complete, e.g. history), so arrival motion never replays.
	msgAppear map[string]time.Time

	ctx                          context.Context
	client                       ipc.Client
	ensure                       func(context.Context) error
	restartDaemon                func(context.Context, app.PrepareRestartParams) error
	daemonRestartRequests        chan app.PrepareRestartParams
	daemonRestarting             *ui.Signal[bool]
	win                          *mygo.Window
	postOverride                 func(func()) // test hook for s.post without a live OS window
	target                       atomic.Value
	changes                      chan struct{}
	retryConnectCh               chan struct{}
	writes                       chan func(context.Context)
	cliWrites                    chan func(context.Context)
	slowRPCSlots                 chan struct{}
	connected                    bool
	starting                     bool
	startup                      *startupTransition
	wasDisconnected              bool
	disconnectDismissed          bool
	reconnectedUntil             time.Time
	shuttingDown                 bool
	closing                      atomic.Bool
	scrollingUntilNano           atomic.Int64
	windowStateInit              bool
	initialViewApplied           bool
	windowHidden                 bool
	windowFocused                bool
	winMaximized                 bool
	winFullScreen                bool
	forceCustomWinControls       bool
	winMinimizeFn                func()
	winMaximizeToggleFn          func()
	winCloseFn                   func()
	lastViewFrameAt              time.Time
	lastViewWallAt               time.Time
	bgResumeSnap                 bool
	bgStalledUpdates             int
	snapshot                     domain.Snapshot
	selected                     string
	sidePanelThreadID            string
	panelResetAnim               bool
	sidebarDragActive            bool
	sidebarDragRawW              float32
	sidebarDragStartCollapsed    bool
	project                      string
	sessions                     map[string]*sessionView
	panels                       map[string]*panelView
	editStatsCache               map[string]cachedEditStats
	parsedToolCache              map[string]cachedParsedTool
	mdStreamStates               map[string]*chatMarkdownStreamState
	recentTimelineViews          []*sessionView
	runPositions                 map[string]int
	threadRunPositions           map[string]threadRunIndex
	runsRevision                 uint64
	lastThemeKey                 string
	lastAppIconKey               string
	framePalette                 palette
	primaryPointerDown           bool
	themeSnapFrames              int
	themeWave                    themeWaveState
	backdropCur                  cachedBackdropCanvas
	backdropOld                  cachedBackdropCanvas
	glassSliderVal               float64
	glassSliderDragging          bool
	wallpaperBlurVal             float64
	wallpaperBlurDragging        bool
	wallpaperTextClarityVal      float64
	wallpaperTextClarityDragging bool
	wallpaperJobs                chan func(context.Context)
	prefs                        prefs
	lastPrefs                    prefs
	layoutWrites                 chan prefs
	layoutDone                   chan struct{}
	draftTimer                   *time.Timer
	notice                       string
	topToast                     topToastState
	settingsOutsidePressed       bool
	needsConfirm                 bool
	confirmPrimary               bool
	confirmTitle                 string
	confirmLabel                 string
	confirmPath                  string
	confirmAction                string
	confirmIcon                  *ui.SVG
	confirm                      func()
	archivedUI                   archivedSessionsUIState
	settings                     bool
	settingsTab                  int
	settingsPageAnim             settingsRevealAnim
	settingsSubAnim              settingsRevealAnim
	settingsQuotaEntered         time.Time
	codexQuotaReset              codexQuotaResetView
	codexQuotaResetPicker        codexQuotaResetPicker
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
	settingsUIFontScroll         *ui.ScrollState
	settingsCodeFontPopOpen      bool
	settingsCodeFontQuery        string
	settingsCodeFontScroll       *ui.ScrollState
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
	sandboxUI                    sandboxSettingsUIState
	updater                      appUpdaterUIState
	desktopNotify                desktopNotifyState
	mp                           modelProvidersUIState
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
	newDelegations               []domain.AgentMention
	newSlashMenu                 slashMenuState
	newAgentMentionMenu          agentMentionMenuState
	composerAttAnims             map[string]*attStripAnim
	runtimeCommands              map[string][]domain.AgentCommand
	runtimeCmdFetching           map[string]context.CancelFunc
	runtimeCmdFailedAt           map[string]time.Time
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
	modelListScroll              *ui.ScrollState
	modelRailScroll              *ui.ScrollState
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
	modelEffortPopKey            string
	modelConfigRowKey            string
	modelPreferredAgent          map[string]string
	modelPreferredEffort         map[string]domain.EffortLevel
	modelRecentPicks             []recentModelPick
	debugPreviewDisabledPicker   bool
	modelPillBarRect             ui.Rect
	modelPillRects               map[string]ui.Rect
	modelSpeedBarRect            ui.Rect
	modelSpeedRects              map[string]ui.Rect
	modelPermMenuOpen            bool
	quickSpeedMenuOpen           bool
	quotaPopOpen                 bool
	topBranch                    topBranchState
	bottomDrawerAvailW           float32 // stage width hint so Git Log Frame 0 renders at exact final width
	bottomDrawerInFlight         bool    // true while bottom drawer slot height is easing (keeps timeline pinned without FollowAnimation/pill strobe)
	bottomDragActive             bool
	bottomDragRawTopH            float32
	railProjectFlyoutID          string // active project key whose right-side Liquid Glass session flyout is open from the 48px rail
	coldStartProbed              bool
	statsPopOpen                 bool
	contextPopOpen               bool
	contextWindowOptionsOpen     bool
	hoveredQuotaRT               string
	quotaCardGroupIdx            map[string]int
	usagePinnedQuotaRT           string
	usageSchedDayFilter          int // 0 = all days, 1..7 = pinned day index + 1
	usageSchedHoveredDay         int // 0 = none, 1..7 = hovered day index + 1
	quotaCockpitEntered          time.Time
	quotaCockpitOpen             bool
	providerQuotas               map[string]app.ProviderQuotaInfo
	providerQuotasLoading        bool
	usageQuotaLayout             int // 0 = cards/dials, 1 = compact matrix
	usageQuotaSource             int // 0 = all, 1 = built-in subscriptions, 2 = custom model providers
	usageSchedExpanded           bool
	usageStats                   domain.UsageStats
	usageStatsLoaded             bool
	usageTrendMetric             int // 0 = turns, 1 = tokens
	usageTrendDays               int // 0 or 14 = 14d (default), 7 = 7d, 30 = 30d
	usageAgentMetric             int // 0 = tokens, 1 = sessions
	usageHoveredDay              int // -1 = none
	settingsModelPopOpen         bool
	customModelDraft             string
	modeMenuOpen                 bool
	hostName                     string
	navHistory                   []string
	navPos                       int
	sidebarRowRects              map[string]ui.Rect
	sidebarProjCollapsed         map[string]bool
	sidebarProjExpandedAll       map[string]bool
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
	wsTabScroll                  *ui.ScrollState
	wsPrevPage                   int
	wsExpanded                   bool
	narrowPage                   int
	narrowSidebarDrawerOpen      bool
	wsDragActive                 bool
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
	probeGenRT                   map[string]uint64
	pendingProbeRT               map[string]pendingRuntimeProbe
	installJobs                  map[string]app.InstallJob
	installOptions               map[string][]app.InstallOption
	installPolling               bool
	installStartPending          map[string]bool
	installProbeSynced           map[string]time.Time
	installMethodMenu            bool
	authJobs                     map[string]app.AuthJob
	authPolling                  bool
	authStartPending             map[string]bool
	authInputText                map[string]string
	imageViewer                  imageLightboxState
	browserSurface               *browserSurfaceHub
	browserInProc                browser.GUIInProcessHost
	browserLastVisibleTab        uint64
	browserVisibleTab            uint64
	browserFull                  browserFullscreen
	browserFastInputTab          uint64
	browserVisibilityPending     bool
}

func Run(client ipc.Client, ensure func(context.Context) error, restart func(context.Context, app.PrepareRestartParams) error, onExit func(), singleInstance *platform.SingleInstance) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &desktop{
		ctx:                   ctx,
		client:                client,
		ensure:                ensure,
		restartDaemon:         restart,
		daemonRestartRequests: make(chan app.PrepareRestartParams, 1),
		changes:               make(chan struct{}, 1),
		retryConnectCh:        make(chan struct{}, 1),
		writes:                make(chan func(context.Context), 256),
		cliWrites:             make(chan func(context.Context), 64),
		slowRPCSlots:          make(chan struct{}, 8),
		starting:              true,
		startup:               &startupTransition{},
		sessions:              make(map[string]*sessionView),
		panels:                make(map[string]*panelView),
		collapsed:             make(map[string]bool),
		settingsRuntime:       "codex",
		runtimeSettings:       domain.DefaultRuntimeSettings(),
		settingsDraft:         domain.DefaultRuntimeSettings(),
		settingsEnvText:       make(map[string]string),
		settingsDataDir:       client.DataDir,
		navPos:                -1,
		usageHoveredDay:       -1,
		browserSurface:        newBrowserSurfaceHub(),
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
	if s.isZH() {
		s.prefs.Language = "zh-Hans"
	}
	if loadedSettings, err := app.LoadRuntimeSettings(client.DataDir); err == nil {
		s.runtimeSettings = loadedSettings
		s.settingsDraft = loadedSettings.Clone()
	}
	if cachedProbes := app.LoadProbeCache(client.DataDir, s.runtimeSettings); len(cachedProbes) > 0 {
		s.probes = cachedProbes
	}
	s.applySavedProviderModels()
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
	s.applyRestoredPrefs()
	var closeOnce sync.Once
	shutdownAll := func() {
		closeOnce.Do(func() {
			if singleInstance != nil {
				singleInstance.SetWindow(0, nil)
			}
			s.closing.Store(true)
			if strings.TrimSpace(s.client.DataDir) != "" {
				s.scheduleLayout(clonePrefs(s.prefs))
				close(s.layoutWrites)
			}
			cancel()
			s.close()
			if onExit != nil {
				onExit()
			}
		})
	}
	mygo.App.SetLanguages("en", "zh-Hans")
	mygo.App.OnNotificationClick(s.handleDesktopNotificationClick)
	mygo.App.OnQuit(shutdownAll)
	mygo.App.WhenReady(func() {
		mygo.App.SetLocale(s.prefs.Language)
		initDark := s.prefs.Appearance == "dark"
		initPal := resolvePalette(s.prefs.Theme, initDark, ui.Preferences{})
		if runtime.GOOS == "darwin" {
			if pngBytes := kephalAppIconPNG(initPal, true); len(pngBytes) > 0 {
				_ = mygo.App.Dock.SetIcon(pngBytes)
			}
		}
		workArea := mygo.Screen.PrimaryDisplay().WorkArea
		initW, initH, initMax := resolveInitialWindowSize(s.prefs, workArea.Width, workArea.Height)
		s.win = mygo.NewWindow(mygo.WindowOptions{
			Title:                buildinfo.AppTitle(),
			Width:                initW,
			Height:               initH,
			MinWidth:             windowMinW,
			MinHeight:            windowMinH,
			Maximized:            initMax,
			TitleBarStyle:        mygo.TitleBarHidden,
			TitleBarHeight:       60,
			HideWindowButtons:    runtime.GOOS == "windows",
			TrafficLightPosition: &mygo.Point{X: 24, Y: 23},
			BackgroundColor:      "light-dark(#F4F1FF, #110E24)",
			Content:              s.browserSurface.windowContent(ui.View(s.view)),
		})
		s.winMaximized = initMax
		if singleInstance != nil {
			singleInstance.SetWindow(s.win.NativeHandle(), func() {
				s.postSafe(func() {
					if s.win == nil || s.closing.Load() {
						return
					}
					s.win.Restore()
					s.win.Show()
					s.win.Focus()
					platform.BringWindowToFront(s.win.NativeHandle())
				})
			})
		}
		s.browserSurface.trackDisplay(s.win)
		if runtime.GOOS != "darwin" {
			if pngBytes := kephalAppIconPNG(initPal, false); len(pngBytes) > 0 {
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
		go writeQueue(s.ctx, s.cliWrites)
		go s.watch()
		go func() {
			name := localHostDisplayName(s.ctx)
			s.post(func() { s.setHostName(name) })
		}()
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
		if pngBytes := kephalAppIconPNG(p, true); len(pngBytes) > 0 {
			_ = mygo.App.Dock.SetIcon(pngBytes)
		}
		return
	}
	if pngBytes := kephalAppIconPNG(p, false); len(pngBytes) > 0 {
		_ = s.win.SetIcon(pngBytes)
	}
}

func (s *desktop) close() {
	shutdownMermaidRenderer()
	s.closeWorkbenchWebViews()
	if s.browserSurface != nil {
		s.browserSurface.close()
	}
	s.browserInProc.Close()
	if s.draftTimer != nil {
		s.draftTimer.Stop()
	}
	if strings.TrimSpace(s.client.DataDir) == "" {
		return
	}
	// The OS can terminate the process when the quit hook returns. Bound
	// the final flush even if the daemon or the filesystem is unavailable.
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	if !s.shuttingDown {
		for id, session := range s.sessions {
			if ctx.Err() != nil {
				break
			}
			if session.editingDraft && !session.sending {
				_ = s.client.Call(ctx, "draft.save", domain.ID(), app.TextParams{
					ThreadID: id, Text: session.draft, Delegations: session.delegations,
				}, nil)
			}
		}
	}
	select {
	case <-s.layoutDone:
	case <-ctx.Done():
	}
}

func (s *desktop) writeLoop() {
	writeQueue(s.ctx, s.writes)
}

func writeQueue(ctx context.Context, writes <-chan func(context.Context)) {
	for {
		select {
		case <-ctx.Done():
			return
		case call, ok := <-writes:
			if !ok || ctx.Err() != nil {
				return
			}
			call(ctx)
		}
	}
}

// queueOrFail runs on the UI thread, including the failure callback.
func (s *desktop) queueOrFail(call func(context.Context), onDrop func(error)) {
	if s.ctx != nil && s.ctx.Err() != nil {
		if onDrop != nil {
			onDrop(s.ctx.Err())
		}
		return
	}
	if s.writes == nil {
		if onDrop != nil {
			onDrop(errors.New(s.tr("Daemon is not connected.")))
		}
		return
	}
	select {
	case s.writes <- call:
	default:
		s.failPendingAction(onDrop)
	}
}

func (s *desktop) failPendingAction(onDrop func(error)) {
	msg := s.tr("Too many pending actions. Try again shortly.")
	if onDrop != nil {
		onDrop(errors.New(msg))
	}
	s.pushWarningToast(msg)
}

func (s *desktop) post(fn func()) bool {
	if s.ctx != nil && s.ctx.Err() == nil {
		if s.postOverride != nil {
			s.postOverride(fn)
			return true
		}
		if s.win != nil {
			s.win.Update(fn)
			return true
		}
	}
	return false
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
	s.rxInit().disconnectDismissed.Set(false)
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
	var cutoff int64
	// seen is the last event whose side effects (DAG list, quota, settings...)
	// have run. It can trail cutoff: the snapshot covers the timeline up to
	// cutoff, but events committed after the last poll still need their hooks.
	var seen int64
	var previousThread string
	cursors := make(map[string]int64)
	var dirty []string
	var checkUpdateAt time.Time
	for s.ctx.Err() == nil && !s.closing.Load() {
		select {
		case req := <-s.daemonRestartRequests:
			err := s.restartDaemon(s.ctx, req)
			s.post(func() { s.finishDaemonRestart(err) })
			if err == nil {
				attached = false
			}
		default:
		}
		if !attached || (!checkUpdateAt.IsZero() && !time.Now().Before(checkUpdateAt)) {
			if s.closing.Load() {
				return
			}
			err := s.ensure(s.ctx)
			var busy *app.DaemonBusyError
			if errors.As(err, &busy) {
				checkUpdateAt = time.Now().Add(5 * time.Second)
			} else if err != nil {
				attached = false
				s.post(func() {
					s.setStarting(false)
					s.setConnected(false)
					s.wasDisconnected = true
					s.disconnectDismissed = false
					s.reconnectedUntil = time.Time{}
					rx := s.rxInit()
					rx.wasDisconnected.Set(true)
					rx.disconnectDismissed.Set(false)
					rx.reconnectedUntil.Set(time.Time{})
				})
				if !s.wait(2 * time.Second) {
					return
				}
				continue
			} else {
				checkUpdateAt = time.Time{}
				attached = false // a deferred update may have replaced the instance
			}
		}
		if !attached {
			attached = true
			cutoff, seen = 0, 0
			clear(cursors)
			dirty = nil
			s.post(func() {
				rx := s.rxInit()
				if s.wasDisconnected {
					s.reconnectedUntil = time.Now().Add(2 * time.Second)
					rx.reconnectedUntil.Set(s.reconnectedUntil)
				}
				s.setConnected(true)
				s.wasDisconnected, s.disconnectDismissed = false, false
				rx.wasDisconnected.Set(false)
				rx.disconnectDismissed.Set(false)
				s.setNotice("")
				s.loadSettings()
				s.resetSandboxConnection()
				s.loadInstallStatus()
				s.loadAuthStatus()
				s.refreshDAGRuns("")
				s.refreshTernStatusForce(true)
				if !s.initialViewApplied && strings.EqualFold(strings.TrimSpace(os.Getenv("KEPHAL_INITIAL_VIEW")), "dag") {
					s.initialViewApplied = true
					s.setWorkbenchMode(workbenchDAG)
				}
				if !s.coldStartProbed {
					s.coldStartProbed = true
					s.probeColdStart()
				} else {
					s.probe()
				}
			})
		}
		id := s.target.Load().(string)
		if id != previousThread {
			delete(cursors, id)
		}
		reqParams := app.ThreadParams{ThreadID: id, ExtraThreads: dirty, TimelineEventsAfter: cutoff, TimelineCursors: cursors}
		var snap domain.Snapshot
		if err := s.client.Call(s.ctx, "snapshot", "", reqParams, &snap); err != nil {
			attached = false
			s.post(func() {
				s.setStarting(false)
				s.setConnected(false)
				s.wasDisconnected = true
				s.disconnectDismissed = false
				s.reconnectedUntil = time.Time{}
				rx := s.rxInit()
				rx.wasDisconnected.Set(true)
				rx.disconnectDismissed.Set(false)
				rx.reconnectedUntil.Set(time.Time{})
			})
			if !s.wait(time.Second) {
				return
			}
			continue
		}
		// Keep at most one snapshot awaiting the UI thread while it is busy.
		applied := make(chan struct{})
		s.post(func() {
			s.useSnapshot(id, snap)
			close(applied)
		})
		select {
		case <-applied:
		case <-s.ctx.Done():
			return
		}
		cutoff = snap.CutoffSeq
		previousThread = id
		// Keep a cursor only for timelines delivered to this client. A background
		// run may be skipped for several refreshes before it produces more output.
		for tid := range cursors {
			if tid != id && !slices.ContainsFunc(snap.Runs, func(r domain.Run) bool { return r.ThreadID == tid && isActiveRunState(r.State) }) {
				delete(cursors, tid)
			}
		}
		if id != "" {
			cursors[id] = cutoff
		}
		for tid := range snap.ExtraTimelines {
			cursors[tid] = cutoff
		}
		if seen == 0 || seen > cutoff {
			seen = cutoff
		}
		attached, dirty, seen = s.follow(id, seen, cutoff, checkUpdateAt)
	}
}

// follow polls events after seq and returns once one past cutoff needs a new
// snapshot. Events up to cutoff are already in the snapshot and only run their
// hooks. It also returns the last event seq it read.
func (s *desktop) follow(id string, seq, cutoff int64, checkUpdateAt time.Time) (bool, []string, int64) {
	for s.target.Load().(string) == id && s.ctx.Err() == nil {
		if len(s.daemonRestartRequests) > 0 || (!checkUpdateAt.IsZero() && !time.Now().Before(checkUpdateAt)) {
			return true, nil, seq
		}
		select {
		case <-s.changes:
			return true, nil, seq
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
		err := s.client.Call(ctx, "events", "", app.EventsParams{After: seq, WaitMillis: 850, ClientKind: "gui"}, &events)
		close(done)
		cancel()
		if err != nil {
			if woke.Load() && s.ctx.Err() == nil {
				return true, nil, seq
			}
			s.post(func() {
				s.setConnected(false)
				s.wasDisconnected = true
				s.disconnectDismissed = false
				s.reconnectedUntil = time.Time{}
				rx := s.rxInit()
				rx.wasDisconnected.Set(true)
				rx.disconnectDismissed.Set(false)
				rx.reconnectedUntil.Set(time.Time{})
			})
			return false, nil, seq
		}
		if len(events) > 0 {
			seq = events[len(events)-1].Seq
			// The composer keeps its local draft and receives its own save acknowledgment.
			events = slices.DeleteFunc(events, func(e domain.Event) bool { return e.Kind == "DraftSaved" })
		}
		var dirty []string
		for _, e := range events {
			if e.Seq > cutoff && e.ThreadID != "" && e.ThreadID != id && !slices.Contains(dirty, e.ThreadID) {
				dirty = append(dirty, e.ThreadID)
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
			if e.Kind == "SettingsUpdated" {
				s.post(func() {
					s.loadSettings()
					s.hydrateModelCatalogNow()
				})
			}
			if e.Kind == "browser.updated" {
				s.post(func() {
					if s.snapshot.BrowserRevision == 0 {
						s.refreshActiveBrowser()
					}
				})
			}
			if e.Kind == "RunFinished" && e.ThreadID != "" {
				tid := e.ThreadID
				s.post(func() {
					s.hydrateCachedQuotaForThread(tid)
				})
			}
			if e.Kind == "DAGRunUpdated" {
				runID := strings.TrimSpace(e.RunID)
				s.post(func() {
					s.onDAGRunUpdated(runID)
				})
			}
		}
		events = slices.DeleteFunc(events, func(e domain.Event) bool { return e.Seq <= cutoff })
		if woke.Load() || (len(events) > 0 && s.target.Load().(string) != id) {
			return true, dirty, seq
		}
		if len(events) > 0 {
			live := false
			toolUpdateOnly := true
			fgEvent := false
			bgPriority := false
			urgent := false
			for _, e := range events {
				if e.ThreadID == "" || e.ThreadID == id {
					fgEvent = true
					switch e.Kind {
					case "RunFinished", "TurnChanges", "ApprovalRequested", "ApprovalDecided", "ApprovalResolved":
						urgent = true
					}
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
			delay := followSnapshotDelay(fgEvent, bgPriority, live, toolUpdateOnly, urgent, s.isTimelineScrolling())
			timer := time.NewTimer(delay)
			select {
			case <-s.changes:
			case <-s.ctx.Done():
			case <-timer.C:
			}
			timer.Stop()
			return true, dirty, seq
		}
	}
	return true, nil, seq
}

func (s *desktop) isTimelineScrolling() bool {
	if s == nil {
		return false
	}
	until := s.scrollingUntilNano.Load()
	return until != 0 && time.Now().UnixNano() < until
}

func followSnapshotDelay(fgEvent, bgPriority, live, toolUpdateOnly, urgent, scrolling bool) time.Duration {
	switch {
	case urgent:
		// Keep turn completion, diff receipts, and approvals immediate.
		return 12 * time.Millisecond
	case !fgEvent && !bgPriority:
		// Pace background-only streaming snapshots so multiple concurrent background
		// tasks never flood the UI thread with full view rebuilds while scrolling.
		if scrolling {
			return 320 * time.Millisecond
		}
		return 180 * time.Millisecond
	case toolUpdateOnly && live:
		// Throttle high-frequency ToolUpdated output streaming.
		if scrolling {
			return 200 * time.Millisecond
		}
		return 120 * time.Millisecond
	case live:
		// Coalesce foreground TextDelta/tool transitions smoothly (~42Hz idle,
		// ~22Hz during active timeline scrolling; streamPacer interpolates between snapshots).
		if scrolling {
			return 45 * time.Millisecond
		}
		return 24 * time.Millisecond
	default:
		if scrolling {
			return 40 * time.Millisecond
		}
		return 20 * time.Millisecond
	}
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
		if _, ok := s.thread(id); ok {
			s.applyBackgroundThreadTimeline(id, domain.ThreadTimeline{Entries: snap.Timeline, HasOlder: snap.HasOlder, Delta: snap.TimelineDelta})
		}
		s.applyBackgroundTimelines(snap)
		return
	}
	if s.starting {
		defer func() {
			// The first snapshot may pick a fallback thread. Wait for that
			// thread's own snapshot before revealing its conversation.
			s.setStarting(s.selected != "" && s.selected != id)
		}()
	}
	prevSnap := s.snapshot
	if !slices.EqualFunc(s.snapshot.Runs, snap.Runs, sameTimelineRun) {
		s.runsChanged()
	}
	browserChanged := snap.BrowserRevision != 0 && snap.BrowserRevision != s.snapshot.BrowserRevision
	s.snapshot = snap
	// Session views own the merged history. The snapshot's transport pages
	// would otherwise keep a second set of entries and stale output alive.
	s.snapshot.Timeline = nil
	s.snapshot.ExtraTimelines = nil
	s.syncSnapshotSignals(prevSnap, s.snapshot)
	defer s.processDesktopNotifications(snap)
	if s.filterProject != "" && s.projectFor(s.filterProject).ID == "" {
		s.filterProject = ""
		s.rxInit().filterProject.Set("")
	}
	if s.project != "" && s.projectFor(s.project).ID == "" {
		s.setProject("")
	}
	if s.project == "" && len(snap.Projects) > 0 {
		s.setProject(snap.Projects[0].ID)
	}
	if s.selected != "" {
		if _, ok := s.current(); !ok {
			s.closeSessionSidePanels()
			s.setSelected("")
			s.prefs.Thread = ""
			s.target.Store("")
			if first, ok := s.firstActiveThread(""); ok && !s.composingNew && s.workbench.mode == workbenchSessions {
				s.selectThread(first)
			}
			return
		}
	}
	if id == "" && len(snap.Threads) > 0 && !s.composingNew && s.workbench.mode == workbenchSessions {
		s.applyBackgroundTimelines(snap)
		if first, ok := s.firstActiveThread(""); ok {
			s.selectThread(first)
		}
		return
	}
	if t, ok := s.current(); ok {
		if browserChanged && s.prefs.ShowWorkspace && s.page == wsPageBrowser {
			s.refreshBrowserState(t.ID, &s.panel(t.ID).browser)
		}
		if s.project == "" {
			s.setProject(t.ProjectID)
		}
		view := s.session(t.ID)
		wasLoaded := view.timelineLoaded
		if !view.loadedDraft {
			view.savedDraft, view.loadedDraft = t.Draft, true
			view.savedDelegations = cloneAgentMentionsUI(t.DraftDelegations)
			if !view.editingDraft {
				view.setDraft(t.Draft)
				view.delegations = cloneAgentMentionsUI(t.DraftDelegations)
				view.rxInit().delegations.Set(view.delegations)
			}
			s.refreshPanel()
			if s.prefs.BottomTab == 1 || (s.prefs.ShowWorkspace && s.page == wsPageTerminal) {
				s.tryAttachTerminal(t.ID)
			}
		}
		view.applyTimeline(domain.ThreadTimeline{Entries: snap.Timeline, HasOlder: snap.HasOlder, Delta: snap.TimelineDelta})
		view.timelineLoaded = true
		view.loadingSince = time.Time{}
		activeRunID := ""
		if ar, hasActive := s.active(t.ID); hasActive {
			activeRunID = ar.ID
		}
		view.syncTimelineSignals(activeRunID)
		if s.isBackgroundFrameStalled(time.Now()) {
			s.bgStalledUpdates++
			s.syncBackgroundSnapshot(t.ID, view)
		}
		if !wasLoaded && !s.starting {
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
	view.applyTimeline(tl)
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
	activeRunID := ""
	if ar, hasActive := s.active(threadID); hasActive {
		activeRunID = ar.ID
	}
	view.syncTimelineSignals(activeRunID)
}

const backgroundFrameStallThreshold = 400 * time.Millisecond

func (s *desktop) attachWindowLifecycleTracking() {
	if s.win == nil {
		return
	}
	rx := s.rxInit()
	s.windowStateInit = true
	s.windowFocused = true
	s.windowHidden = s.win.IsMinimized()
	s.winMaximized = s.win.IsMaximized()
	s.winFullScreen = s.win.IsFullScreen()
	rx.windowFocused.Set(true)
	rx.windowHidden.Set(s.windowHidden)
	rx.winMaximized.Set(s.winMaximized)
	rx.winFullScreen.Set(s.winFullScreen)
	s.win.OnFocus(func() { s.onWindowFocused() })
	s.win.OnBlur(func() {
		s.windowStateInit = true
		s.windowFocused = false
		rx.windowFocused.Set(false)
	})
	mygo.App.OnDidBecomeActive(func() {
		s.postSafe(func() {
			if s.win != nil && !s.win.IsMinimized() {
				s.onWindowFocused()
			}
		})
	})
	mygo.App.OnDidResignActive(func() {
		s.postSafe(func() {
			s.windowStateInit = true
			s.windowFocused = false
			rx.windowFocused.Set(false)
		})
	})
	s.win.OnMinimize(func() {
		s.windowStateInit = true
		s.windowHidden = true
		rx.windowHidden.Set(true)
	})
	s.win.OnRestore(func() { s.onWindowRestored() })
	s.win.OnMaximize(func() {
		s.winMaximized = true
		rx.winMaximized.Set(true)
	})
	s.win.OnUnmaximize(func() {
		s.winMaximized = false
		rx.winMaximized.Set(false)
	})
	s.win.OnEnterFullScreen(func() {
		s.winFullScreen = true
		rx.winFullScreen.Set(true)
	})
	s.win.OnLeaveFullScreen(func() {
		s.winFullScreen = false
		rx.winFullScreen.Set(false)
	})
}

func (s *desktop) onWindowFocused() {
	rx := s.rxInit()
	s.windowStateInit = true
	s.windowFocused = true
	if s.win != nil {
		s.windowHidden = s.win.IsMinimized()
	}
	if !s.windowHidden && s.shouldSnapOnResume(time.Now()) {
		s.bgResumeSnap = true
	}
	rx.windowFocused.Set(true)
	rx.windowHidden.Set(s.windowHidden)
}

func (s *desktop) onWindowRestored() {
	rx := s.rxInit()
	s.windowStateInit = true
	s.windowHidden = false
	s.bgResumeSnap = true
	rx.windowHidden.Set(false)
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

// attachViewLifecycleWatch syncs MyGo 1.0's reactive WindowHidden/WindowActive readers
// with desktop's background stall tracking.
func (s *desktop) attachViewLifecycleWatch(c *ui.Context) {
	rx := s.rxInit()
	type winState struct{ hidden, active bool }
	ui.Watch(func() winState {
		return winState{hidden: c.WindowHidden().Get(), active: c.WindowActive().Get()}
	}, func(cur, prev winState) {
		now := c.Now()
		wasHidden := s.windowHidden
		wasFocused := s.windowFocused
		inited := s.windowStateInit
		s.windowStateInit = true
		s.windowHidden = cur.hidden
		s.windowFocused = cur.active
		rx.windowHidden.Set(cur.hidden)
		rx.windowFocused.Set(cur.active)
		var frameGap time.Duration
		if !s.lastViewFrameAt.IsZero() {
			frameGap = now.Sub(s.lastViewFrameAt)
		}
		wokeFromHidden := wasHidden && !cur.hidden
		wokeFromUnfocusedStall := inited && !wasFocused && cur.active &&
			(s.bgStalledUpdates > 0 || frameGap >= backgroundFrameStallThreshold)
		if wokeFromHidden || wokeFromUnfocusedStall {
			s.bgResumeSnap = true
		}
		if !cur.hidden {
			s.lastViewFrameAt = now
			s.lastViewWallAt = time.Now()
			s.bgStalledUpdates = 0
		}
	})
}

// syncBackgroundSnapshot keeps session arrival/settle state current while the UI frame
// loop is paused (minimized/hidden) or occluded in the background, so returning to focus
// immediately shows the up-to-date conversation with zero stale catch-up animations.
func (s *desktop) syncBackgroundSnapshot(threadID string, v *sessionView) {
	if v == nil || !v.historySeeded {
		return
	}
	seedEntries := v.knownEntries == nil
	if seedEntries {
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
			if st := v.turnSettle[r.ID]; st == nil || st.phase != settleDone {
				v.turnSettle[r.ID] = &runSettleState{phase: settleDone, progress: 1}
			}
			if v.turnChangesReveal == nil {
				v.turnChangesReveal = make(map[string]*turnChangesRevealAnim, 8)
			}
			key := "turn-changes/" + r.ID
			if rev := v.turnChangesReveal[key]; rev == nil || rev.phase != changesDone {
				v.turnChangesReveal[key] = &turnChangesRevealAnim{phase: changesDone, progress: 1}
			}
		}
	}
	newEntries := seedEntries || (v.arrivalsRevision != v.historyRevision && !v.onlyStreamContentChangedSince(v.arrivalsRevision))
	clearFinished := len(completedRuns) > 0 && (len(v.liveArrived) > 0 || len(v.entryRevealing) > 0)
	if newEntries || clearFinished {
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
	}
	v.arrivalsRevision = v.historyRevision
	clear(v.liveToolBarSnap)
	clear(v.toolSettleAnims)
	clear(v.liveStepSnap)
	clear(v.stepSettleAnims)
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
		v := &sessionView{expanded: make(map[string]bool), timelineScroll: ui.NewScrollState()}
		v.rxInit()
		s.sessions[id] = v
	}
	return s.sessions[id]
}

func (s *desktop) panel(id string) *panelView {
	if s.panels == nil {
		s.panels = make(map[string]*panelView)
	}
	if s.panels[id] == nil {
		pv := &panelView{dir: ".", fileScroll: ui.NewScrollState(), changeScroll: ui.NewScrollState()}
		pv.rxInit()
		s.panels[id] = pv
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

func localHostDisplayName(ctx context.Context) string {
	if runtime.GOOS == "darwin" {
		ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if out, err := exec.CommandContext(ctx, "scutil", "--get", "ComputerName").Output(); err == nil {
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
	return "Workstation"
}

// closeSessionSidePanels closes all session-scoped sidebars and drawers
// (subagent panel, right workspace inspector, bottom terminal/verification drawer,
// and image viewer) so panels from one thread never leak into another thread.
func (s *desktop) closeSessionSidePanels() {
	s.setSubagentPanelOpen(false)
	s.setSelectedSubagentID("")
	s.setSubagentFilterAgent("")
	s.setShowWorkspace(false)
	s.setWsExpanded(false)
	s.setShowChecks(false)
	s.imageViewer.open = false
	s.rxInit().imageViewerOpen.Set(false)
	s.panelResetAnim = true
}

func (s *desktop) applyRestoredPrefs() {
	rx := s.rxInit()
	s.setSelected(s.prefs.Thread)
	s.setProject(s.prefs.Project)
	s.target.Store(s.selected)
	if s.prefs.CLIMode {
		s.workbench.cliMode = true
		s.workbench.mode = workbenchCLI
		s.workbench.activeBlockID = s.prefs.ActiveCLIBlockID
		s.wbRx().activeBlockID.Set(s.workbench.activeBlockID)
		rx.cliMode.Set(true)
		rx.workbenchMode.Set(workbenchCLI)
	}
	if len(s.prefs.WorkspaceTabs) > 0 || s.prefs.WorkspacePage == wsPageLauncher {
		s.wsOpenTabs = slices.Clone(s.prefs.WorkspaceTabs)
		page := s.prefs.WorkspacePage
		if page != wsPageLauncher && !slices.Contains(s.wsOpenTabs, page) {
			page = s.wsOpenTabs[0]
		}
		s.setPage(page)
	}
	rx.showWorkspace.Set(s.prefs.ShowWorkspace)
	s.bumpWorkbench()
}

func (s *desktop) persistLayout() {
	s.prefs.Sidebar = clampSidebarWidth(s.prefs.Sidebar)
	if s.ctx == nil || s.ctx.Err() != nil || s.closing.Load() ||
		strings.TrimSpace(s.client.DataDir) == "" || prefsEqual(s.prefs, s.lastPrefs) {
		return
	}
	p := clonePrefs(s.prefs)
	s.scheduleLayout(p)
	s.lastPrefs = p
}

func (s *desktop) scheduleLayout(p prefs) {
	if s.layoutWrites == nil {
		s.layoutWrites = make(chan prefs, 1)
		s.layoutDone = make(chan struct{})
		go writeLayouts(s.ctx, s.client, s.layoutWrites, s.layoutDone, s.lastPrefs.Language)
	}
	// Only the UI thread publishes. Replace the pending snapshot while the
	// worker is writing an earlier one.
	select {
	case <-s.layoutWrites:
	default:
	}
	s.layoutWrites <- p
}

func writeLayouts(ctx context.Context, client ipc.Client, updates <-chan prefs, done chan<- struct{}, language string) {
	defer close(done)
	var pending *prefs
	defer func() {
		select {
		case latest, ok := <-updates:
			if ok {
				pending = &latest
			}
		default:
		}
		if pending != nil {
			_ = writePrefs(client.DataDir, *pending)
		}
	}()
	const debounce = 200 * time.Millisecond
	timer := time.NewTimer(debounce)
	timer.Stop()
	defer timer.Stop()
	var writeAt <-chan time.Time
	for {
		select {
		case p, ok := <-updates:
			if !ok {
				return
			}
			pending = &p
			timer.Reset(debounce)
			writeAt = timer.C
		case <-writeAt:
			p := *pending
			pending, writeAt = nil, nil
			if err := writePrefs(client.DataDir, p); err == nil && p.Language != language && ctx.Err() == nil {
				callCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
				if client.Call(callCtx, "browser.sync_language", "", nil, nil) == nil {
					language = p.Language
				}
				cancel()
			}
		case <-ctx.Done():
			return
		}
	}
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
