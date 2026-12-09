package ui

import (
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
	"kephal/internal/workspace"
)

// currentThreadState pairs the active thread with whether one is currently selected.
type currentThreadState struct {
	Thread domain.Thread
	Found  bool
}

// desktopSignals holds the fine-grained MyGo 1.0 reactive graph for *desktop.
// All signals are created lazily once via (*desktop).rxInit() with their initial
// values seeded from desktop's plain fields (preserving zero-value &desktop{...}
// initialization in unit tests without causing OwnedWrites during mount).
type desktopSignals struct {
	// Preferences & appearance (fine-grained per preference)
	theme                *ui.Signal[string]
	appearance           *ui.Signal[string]
	language             *ui.Signal[string]
	uiFont               *ui.Signal[string]
	codeFont             *ui.Signal[string]
	chatFontSize         *ui.Signal[int]
	reduceMotion         *ui.Signal[bool]
	glassTransparency    *ui.Signal[int]
	wallpaper            *ui.Signal[string]
	wallpaperBlur        *ui.Signal[int]
	wallpaperTextClarity *ui.Signal[int]
	wallpaperFit         *ui.Signal[string]
	wallpaperLoadedRev   *ui.Signal[uint64]
	sidebarW             *ui.Signal[float32]
	mainPct              *ui.Signal[float32]
	terminalSplit        *ui.Signal[float32]
	sidebarHidden        *ui.Signal[bool]
	showWorkspace        *ui.Signal[bool]
	showChecks           *ui.Signal[bool]
	diffSplit            *ui.Signal[bool]
	bottomTab            *ui.Signal[int]
	settledCollapsed     *ui.Signal[bool]
	projectsCollapsed    *ui.Signal[bool]
	prefsRev             *ui.Signal[uint64]

	// Connection, lifecycle & window chrome
	connected           *ui.Signal[bool]
	starting            *ui.Signal[bool]
	wasDisconnected     *ui.Signal[bool]
	disconnectDismissed *ui.Signal[bool]
	reconnectedUntil    *ui.Signal[time.Time]
	windowHidden        *ui.Signal[bool]
	windowFocused       *ui.Signal[bool]
	winMaximized        *ui.Signal[bool]
	winFullScreen       *ui.Signal[bool]
	notice              *ui.Signal[string]
	topToastRev         *ui.Signal[uint64]
	hostName            *ui.Signal[string]

	// Daemon snapshot collections (fine-grained per domain slice)
	projects    *ui.Signal[[]domain.Project]
	threads     *ui.Signal[[]domain.Thread]
	runs        *ui.Signal[[]domain.Run]
	runsRev     *ui.Signal[uint64]
	approvals   *ui.Signal[[]domain.Approval]
	tasks       *ui.Signal[[]domain.Task]
	snapshotRev *ui.Signal[uint64]

	// Navigation, shell & active surfaces
	selected                *ui.Signal[string]
	selectedSel             *ui.Selector[string]
	project                 *ui.Signal[string]
	composingNew            *ui.Signal[bool]
	settings                *ui.Signal[bool]
	settingsTab             *ui.Signal[int]
	workbenchMode           *ui.Signal[workbenchMode]
	cliMode                 *ui.Signal[bool]
	page                    *ui.Signal[int]
	wsExpanded              *ui.Signal[bool]
	narrowPage              *ui.Signal[int]
	narrowSidebarDrawerOpen *ui.Signal[bool]
	railProjectFlyoutID     *ui.Signal[string]
	subagentPanelOpen       *ui.Signal[bool]
	selectedSubagentID      *ui.Signal[string]
	subagentFilterAgent     *ui.Signal[string]
	paletteOpen             *ui.Signal[bool]
	paletteQuery            *ui.Signal[string]
	paletteIndex            *ui.Signal[int]
	paletteOpenedByKbd      *ui.Signal[bool]
	paletteFocusRev         *ui.Signal[uint64]
	needsConfirm            *ui.Signal[bool]
	confirmRev              *ui.Signal[uint64]
	reviewOpen              *ui.Signal[bool]
	imageViewerOpen         *ui.Signal[bool]
	imageViewerRev          *ui.Signal[uint64]
	handoffOpen             *ui.Signal[bool]
	handoffRev              *ui.Signal[uint64]
	pickerOpen              *ui.Signal[bool]
	pickerRev               *ui.Signal[uint64]

	// Live shell resize / switch / focus signals
	sidebarDragActive     *ui.Signal[bool]
	sidebarDragRawW       *ui.Signal[float32]
	wsDragActive          *ui.Signal[bool]
	wsDragRawMainW        *ui.Signal[float32]
	bottomDragActive      *ui.Signal[bool]
	stageAnimActive       *ui.Signal[bool]
	sessionSwitchGen      *ui.Signal[int]
	panelResetRev         *ui.Signal[uint64]
	searchFocusRev        *ui.Signal[uint64]
	projectFilterFocusRev *ui.Signal[uint64]
	titleGenRev           *ui.Signal[uint64]

	// Sidebar search & filtering
	search                 *ui.Signal[string]
	filterMenuOpen         *ui.Signal[bool]
	projectFilterQuery     *ui.Signal[string]
	filterProject          *ui.Signal[string]
	filterActiveOnly       *ui.Signal[bool]
	collapsed              *ui.Set[string]
	sidebarProjCollapsed   *ui.Set[string]
	sidebarProjExpandedAll *ui.Set[string]
	sidebarDAGGroups       *ui.Set[string]
	sidebarCLIGlideActive  *ui.Signal[bool]
	sidebarCLITabElements  map[string]ui.Element
	desktopDAGTree         *ui.Memo[sidebarDAGTree]
	lastSidebarDAGTree     sidebarDAGTree

	// New-thread composer & model/effort/speed/permission popovers
	newDraft             *ui.Signal[string]
	newSending           *ui.Signal[bool]
	newAttachments       *ui.Signal[[]domain.Attachment]
	newSkills            *ui.Signal[[]domain.SkillInvocation]
	newDelegations       *ui.Signal[[]domain.AgentMention]
	newModel             *ui.Signal[string]
	newRuntime           *ui.Signal[string]
	newEffort            *ui.Signal[domain.EffortLevel]
	newServiceTier       *ui.Signal[domain.ServiceTier]
	newPermMode          *ui.Signal[domain.PermissionMode]
	newWorkspaceMode     *ui.Signal[domain.WorkspaceMode]
	newPermMenuOpen      *ui.Signal[bool]
	newWorkspaceMenuOpen *ui.Signal[bool]
	newModelPopOpen      *ui.Signal[bool]
	newEffortPopOpen     *ui.Signal[bool]
	newSpeedPopOpen      *ui.Signal[bool]
	newProjectMenuOpen   *ui.Signal[bool]
	modelPopOpen         *ui.Signal[bool]
	effortPopOpen        *ui.Signal[bool]
	speedPopOpen         *ui.Signal[bool]
	composerPermMenuOpen *ui.Signal[bool]
	composerSpeedMenu    *ui.Signal[bool]
	modelPermMenuOpen    *ui.Signal[bool]
	quickSpeedMenuOpen   *ui.Signal[bool]
	modelSearch          *ui.Signal[string]
	modelSelectedIdx     *ui.Signal[int]
	modelProviderTab     *ui.Signal[string]
	modelManageOpen      *ui.Signal[bool]
	modelConfigRowKey    *ui.Signal[string]
	modelEffortPopKey    *ui.Signal[string]
	modelAgentMenuRT     *ui.Signal[string]
	customModelDraft     *ui.Signal[string]
	modeMenuOpen         *ui.Signal[bool]

	// HUD, quota, telemetry & stats popovers
	quotaPopOpen             *ui.Signal[bool]
	statsPopOpen             *ui.Signal[bool]
	contextPopOpen           *ui.Signal[bool]
	contextWindowOptionsOpen *ui.Signal[bool]
	quotaCockpitOpen         *ui.Signal[bool]
	usageRev                 *ui.Signal[uint64]

	// Settings popovers & subsystem revision signals
	settingsRuntime              *ui.Signal[string]
	settingsRuntimeQuery         *ui.Signal[string]
	settingsRuntimePopOpen       *ui.Signal[bool]
	settingsProjectID            *ui.Signal[string]
	settingsProjectPopOpen       *ui.Signal[bool]
	settingsProjectQuery         *ui.Signal[string]
	settingsProjectNameDraft     *ui.Signal[string]
	settingsProjectIconPopOpen   *ui.Signal[bool]
	settingsProjectIconText      *ui.Signal[string]
	settingsProjectModelPopOpen  *ui.Signal[bool]
	settingsProjectEffortPopOpen *ui.Signal[bool]
	settingsProjectWorkspaceMenu *ui.Signal[bool]
	settingsTitleModelPopOpen    *ui.Signal[bool]
	settingsUIFontPopOpen        *ui.Signal[bool]
	settingsUIFontQuery          *ui.Signal[string]
	settingsCodeFontPopOpen      *ui.Signal[bool]
	settingsCodeFontQuery        *ui.Signal[string]
	settingsModelPopOpen         *ui.Signal[bool]
	settingsEnvOpen              *ui.Signal[bool]
	installMethodMenu            *ui.Signal[bool]
	settingsRev                  *ui.Signal[uint64]
	sandboxRev                   *ui.Signal[int]
	probesRev                    *ui.Signal[uint64]
	extRev                       *ui.Signal[uint64]
	computerRev                  *ui.Signal[uint64]
	updaterRev                   *ui.Signal[uint64]
	desktopNotifyRev             *ui.Signal[uint64]
	relayRev                     *ui.Signal[uint64]
	cliTermRev                   *ui.Signal[uint64]
	mpRev                        *ui.Signal[uint64]
	archivedRev                  *ui.Signal[uint64]
	workbenchRev                 *ui.Signal[uint64]
	topBranchRev                 *ui.Signal[uint64]
	codexQuotaResetRev           *ui.Signal[uint64]

	// Browser fullscreen & theme wave
	browserFullTabID  *ui.Signal[uint64]
	themeWaveActive   *ui.Signal[bool]
	themeWaveProgress *ui.Signal[float32]
	themeSnapActive   *ui.Signal[bool]

	// View-owned derived memos (created once when s.view() mounts)
	viewCtx       *ui.Context
	viewBound     bool
	paletteMemo   *ui.Memo[palette]
	currentThread *ui.Memo[currentThreadState]
}

// sessionSignals holds fine-grained reactive state for one thread's sessionView.
type sessionSignals struct {
	draft                 *ui.Signal[string]
	sending               *ui.Signal[bool]
	attachments           *ui.Signal[[]domain.Attachment]
	skills                *ui.Signal[[]domain.SkillInvocation]
	delegations           *ui.Signal[[]domain.AgentMention]
	annotations           *ui.Signal[[]chatQuoteAnnotation]
	annotationsPopOpen    *ui.Signal[bool]
	activeAnnotationPinID *ui.Signal[string]
	historyRev            *ui.Signal[uint64]
	streamRev             *ui.Signal[uint64]
	timelineLoaded        *ui.Signal[bool]
	older                 *ui.Signal[bool]
	fetching              *ui.Signal[bool]
	expanded              *ui.Set[string]
	planCapsuleOpen       *ui.Signal[bool]
	queueCollapsed        *ui.Signal[bool]
	editingQueueID        *ui.Signal[string]
	editingQueueDraft     *ui.Signal[string]
	asyncAsksRev          *ui.Signal[uint64]
	slashMenuRev          *ui.Signal[uint64]
	mentionMenuRev        *ui.Signal[uint64]
	subagentsRev          *ui.Signal[uint64]
	liveGraceRev          *ui.Signal[uint64]
	navHighlightKey       *ui.Signal[string]
	navHighlightSel       *ui.Selector[string]

	// Per-entry streaming signals so TextDelta updates ONLY the streaming row/paragraph.
	entryText map[string]*ui.Signal[string]
	entryDone map[string]*ui.Signal[bool]
	entryData map[string]*ui.Signal[domain.Entry]
}

// panelSignals holds fine-grained reactive state for one thread's panelView.
type panelSignals struct {
	fileFilter     *ui.Signal[string]
	files          *ui.Signal[[]workspace.FileNode]
	changes        *ui.Signal[[]workspace.Change]
	file           *ui.Signal[workspace.File]
	mdPreview      *ui.Signal[bool]
	busy           *ui.Signal[bool]
	loaded         *ui.Signal[bool]
	saving         *ui.Signal[bool]
	listingChanges *ui.Signal[bool]
	issue          *ui.Signal[string]
	diffRev        *ui.Signal[uint64]
	terminalRev    *ui.Signal[uint64]
	browserRev     *ui.Signal[uint64]
	ghRev          *ui.Signal[uint64]
	gitLogRev      *ui.Signal[uint64]
}

func (s *desktop) rxInit() *desktopSignals {
	if s.rx != nil {
		return s.rx
	}
	selectedSig := ui.NewSignal(s.selected)
	collapsed := ui.NewSet[string]()
	for k, on := range s.collapsed {
		if on {
			collapsed.Add(k)
		}
	}
	projCollapsed := ui.NewSet[string]()
	for k, on := range s.sidebarProjCollapsed {
		if on {
			projCollapsed.Add(k)
		}
	}
	projExpandedAll := ui.NewSet[string]()
	for k, on := range s.sidebarProjExpandedAll {
		if on {
			projExpandedAll.Add(k)
		}
	}
	dagGroups := ui.NewSet[string]()
	for key, open := range s.workbench.dag.sidebarExpanded {
		if open {
			dagGroups.Add(key)
		}
	}
	s.rx = &desktopSignals{
		theme:                ui.NewSignal(s.prefs.Theme),
		appearance:           ui.NewSignal(s.prefs.Appearance),
		language:             ui.NewSignal(s.prefs.Language),
		uiFont:               ui.NewSignal(s.prefs.UIFont),
		codeFont:             ui.NewSignal(s.prefs.CodeFont),
		chatFontSize:         ui.NewSignal(s.prefs.ChatFontSize),
		reduceMotion:         ui.NewSignal(s.prefs.ReduceMotion),
		glassTransparency:    ui.NewSignal(s.prefs.glassTransparency()),
		wallpaper:            ui.NewSignal(s.prefs.Wallpaper),
		wallpaperBlur:        ui.NewSignal(s.prefs.wallpaperBlur()),
		wallpaperTextClarity: ui.NewSignal(s.prefs.wallpaperTextClarity()),
		wallpaperFit:         ui.NewSignal(s.prefs.wallpaperFit()),
		wallpaperLoadedRev:   ui.NewSignal[uint64](0),
		sidebarW:             ui.NewSignal(s.prefs.Sidebar),
		mainPct:              ui.NewSignal(s.prefs.Main),
		terminalSplit:        ui.NewSignal(s.prefs.TerminalSplit),
		sidebarHidden:        ui.NewSignal(s.prefs.SidebarHidden),
		showWorkspace:        ui.NewSignal(s.prefs.ShowWorkspace),
		showChecks:           ui.NewSignal(s.prefs.ShowChecks),
		diffSplit:            ui.NewSignal(s.prefs.DiffSplit),
		bottomTab:            ui.NewSignal(s.prefs.BottomTab),
		settledCollapsed:     ui.NewSignal(s.prefs.SettledCollapsed),
		projectsCollapsed:    ui.NewSignal(s.prefs.ProjectsCollapsed),
		prefsRev:             ui.NewSignal[uint64](0),

		connected:           ui.NewSignal(s.connected),
		starting:            ui.NewSignal(s.starting),
		wasDisconnected:     ui.NewSignal(s.wasDisconnected),
		disconnectDismissed: ui.NewSignal(s.disconnectDismissed),
		reconnectedUntil:    ui.NewSignal(s.reconnectedUntil),
		windowHidden:        ui.NewSignal(s.windowHidden),
		windowFocused:       ui.NewSignal(s.windowFocused),
		winMaximized:        ui.NewSignal(s.winMaximized),
		winFullScreen:       ui.NewSignal(s.winFullScreen),
		notice:              ui.NewSignal(s.notice),
		topToastRev:         ui.NewSignal[uint64](0),
		hostName:            ui.NewSignal(s.hostName),

		projects:    ui.NewSignalFunc(s.snapshot.Projects, nil),
		threads:     ui.NewSignalFunc(s.snapshot.Threads, nil),
		runs:        ui.NewSignalFunc(s.snapshot.Runs, nil),
		runsRev:     ui.NewSignal(s.runsRevision),
		approvals:   ui.NewSignalFunc(s.snapshot.Approvals, nil),
		tasks:       ui.NewSignalFunc(s.snapshot.Tasks, nil),
		snapshotRev: ui.NewSignal[uint64](0),

		selected:                selectedSig,
		selectedSel:             ui.NewSelector[string](selectedSig),
		project:                 ui.NewSignal(s.project),
		composingNew:            ui.NewSignal(s.composingNew),
		settings:                ui.NewSignal(s.settings),
		settingsTab:             ui.NewSignal(s.settingsTab),
		workbenchMode:           ui.NewSignal(s.workbench.mode),
		cliMode:                 ui.NewSignal(s.workbench.cliMode),
		page:                    ui.NewSignal(s.page),
		wsExpanded:              ui.NewSignal(s.wsExpanded),
		narrowPage:              ui.NewSignal(s.narrowPage),
		narrowSidebarDrawerOpen: ui.NewSignal(s.narrowSidebarDrawerOpen),
		railProjectFlyoutID:     ui.NewSignal(s.railProjectFlyoutID),
		subagentPanelOpen:       ui.NewSignal(s.subagentPanelOpen),
		selectedSubagentID:      ui.NewSignal(s.selectedSubagentID),
		subagentFilterAgent:     ui.NewSignal(s.subagentFilterAgent),
		paletteOpen:             ui.NewSignal(s.paletteOpen),
		paletteQuery:            ui.NewSignal(s.paletteQuery),
		paletteIndex:            ui.NewSignal(s.paletteIndex),
		paletteOpenedByKbd:      ui.NewSignal(false),
		paletteFocusRev:         ui.NewSignal[uint64](0),
		needsConfirm:            ui.NewSignal(s.needsConfirm),
		confirmRev:              ui.NewSignal[uint64](0),
		reviewOpen:              ui.NewSignal(s.reviewOpen),
		imageViewerOpen:         ui.NewSignal(s.imageViewer.open),
		imageViewerRev:          ui.NewSignal[uint64](0),
		handoffOpen:             ui.NewSignal(s.handoff.open),
		handoffRev:              ui.NewSignal[uint64](0),
		pickerOpen:              ui.NewSignal(s.picker.open),
		pickerRev:               ui.NewSignal[uint64](0),

		sidebarDragActive:     ui.NewSignal(s.sidebarDragActive),
		sidebarDragRawW:       ui.NewSignal(s.sidebarDragRawW),
		wsDragActive:          ui.NewSignal(s.wsDragActive),
		wsDragRawMainW:        ui.NewSignal(s.wsDragRawMainW),
		bottomDragActive:      ui.NewSignal(s.bottomDragActive),
		stageAnimActive:       ui.NewSignal(s.workbench.stageAnim.active),
		sessionSwitchGen:      ui.NewSignal(s.sessionSwitchGen),
		panelResetRev:         ui.NewSignal[uint64](0),
		searchFocusRev:        ui.NewSignal[uint64](0),
		projectFilterFocusRev: ui.NewSignal[uint64](0),
		titleGenRev:           ui.NewSignal[uint64](0),

		search:                 ui.NewSignal(s.search),
		filterMenuOpen:         ui.NewSignal(s.filterMenuOpen),
		projectFilterQuery:     ui.NewSignal(s.projectFilterQuery),
		filterProject:          ui.NewSignal(s.filterProject),
		filterActiveOnly:       ui.NewSignal(s.filterActiveOnly),
		collapsed:              collapsed,
		sidebarProjCollapsed:   projCollapsed,
		sidebarProjExpandedAll: projExpandedAll,
		sidebarDAGGroups:       dagGroups,
		sidebarCLIGlideActive:  ui.NewSignal(false),
		sidebarCLITabElements:  make(map[string]ui.Element),

		newDraft:             ui.NewSignal(s.newDraft),
		newSending:           ui.NewSignal(s.newSending),
		newAttachments:       ui.NewSignalFunc(s.newAttachments, nil),
		newSkills:            ui.NewSignalFunc(s.newSkills, nil),
		newDelegations:       ui.NewSignalFunc(s.newDelegations, nil),
		newModel:             ui.NewSignal(s.newModel),
		newRuntime:           ui.NewSignal(s.newRuntime),
		newEffort:            ui.NewSignal(s.newEffort),
		newServiceTier:       ui.NewSignal(s.newServiceTier),
		newPermMode:          ui.NewSignal(s.newPermMode),
		newWorkspaceMode:     ui.NewSignal(s.newWorkspaceMode),
		newPermMenuOpen:      ui.NewSignal(s.newPermMenuOpen),
		newWorkspaceMenuOpen: ui.NewSignal(s.newWorkspaceMenuOpen),
		newModelPopOpen:      ui.NewSignal(s.newModelPopOpen),
		newEffortPopOpen:     ui.NewSignal(s.newEffortPopOpen),
		newSpeedPopOpen:      ui.NewSignal(s.newSpeedPopOpen),
		newProjectMenuOpen:   ui.NewSignal(s.newProjectMenuOpen),
		modelPopOpen:         ui.NewSignal(s.modelPopOpen),
		effortPopOpen:        ui.NewSignal(s.effortPopOpen),
		speedPopOpen:         ui.NewSignal(s.speedPopOpen),
		composerPermMenuOpen: ui.NewSignal(s.composerPermMenuOpen),
		composerSpeedMenu:    ui.NewSignal(s.composerSpeedMenuOpen),
		modelPermMenuOpen:    ui.NewSignal(s.modelPermMenuOpen),
		quickSpeedMenuOpen:   ui.NewSignal(s.quickSpeedMenuOpen),
		modelSearch:          ui.NewSignal(s.modelSearch),
		modelSelectedIdx:     ui.NewSignal(s.modelSelectedIdx),
		modelProviderTab:     ui.NewSignal(s.modelProviderTab),
		modelManageOpen:      ui.NewSignal(s.modelManageOpen),
		modelConfigRowKey:    ui.NewSignal(s.modelConfigRowKey),
		modelEffortPopKey:    ui.NewSignal(s.modelEffortPopKey),
		modelAgentMenuRT:     ui.NewSignal(s.modelAgentMenuRT),
		customModelDraft:     ui.NewSignal(s.customModelDraft),
		modeMenuOpen:         ui.NewSignal(s.modeMenuOpen),

		quotaPopOpen:             ui.NewSignal(s.quotaPopOpen),
		statsPopOpen:             ui.NewSignal(s.statsPopOpen),
		contextPopOpen:           ui.NewSignal(s.contextPopOpen),
		contextWindowOptionsOpen: ui.NewSignal(s.contextWindowOptionsOpen),
		quotaCockpitOpen:         ui.NewSignal(s.quotaCockpitOpen),
		usageRev:                 ui.NewSignal[uint64](0),

		settingsRuntime:              ui.NewSignal(s.settingsRuntime),
		settingsRuntimeQuery:         ui.NewSignal(s.settingsRuntimeQuery),
		settingsRuntimePopOpen:       ui.NewSignal(s.settingsRuntimePopOpen),
		settingsProjectID:            ui.NewSignal(s.settingsProjectID),
		settingsProjectPopOpen:       ui.NewSignal(s.settingsProjectPopOpen),
		settingsProjectQuery:         ui.NewSignal(s.settingsProjectQuery),
		settingsProjectNameDraft:     ui.NewSignal(s.settingsProjectNameDraft),
		settingsProjectIconPopOpen:   ui.NewSignal(s.settingsProjectIconPopOpen),
		settingsProjectIconText:      ui.NewSignal(s.settingsProjectIconText),
		settingsProjectModelPopOpen:  ui.NewSignal(s.settingsProjectModelPopOpen),
		settingsProjectEffortPopOpen: ui.NewSignal(s.settingsProjectEffortPopOpen),
		settingsProjectWorkspaceMenu: ui.NewSignal(s.settingsProjectWorkspaceMenu),
		settingsTitleModelPopOpen:    ui.NewSignal(s.settingsTitleModelPopOpen),
		settingsUIFontPopOpen:        ui.NewSignal(s.settingsUIFontPopOpen),
		settingsUIFontQuery:          ui.NewSignal(s.settingsUIFontQuery),
		settingsCodeFontPopOpen:      ui.NewSignal(s.settingsCodeFontPopOpen),
		settingsCodeFontQuery:        ui.NewSignal(s.settingsCodeFontQuery),
		settingsModelPopOpen:         ui.NewSignal(s.settingsModelPopOpen),
		settingsEnvOpen:              ui.NewSignal(s.settingsEnvOpen),
		installMethodMenu:            ui.NewSignal(s.installMethodMenu),
		settingsRev:                  ui.NewSignal[uint64](0),
		sandboxRev:                   ui.NewSignal(0),
		probesRev:                    ui.NewSignal[uint64](0),
		extRev:                       ui.NewSignal[uint64](0),
		computerRev:                  ui.NewSignal[uint64](0),
		updaterRev:                   ui.NewSignal[uint64](0),
		desktopNotifyRev:             ui.NewSignal[uint64](0),
		relayRev:                     ui.NewSignal[uint64](0),
		cliTermRev:                   ui.NewSignal[uint64](0),
		mpRev:                        ui.NewSignal[uint64](0),
		archivedRev:                  ui.NewSignal[uint64](0),
		workbenchRev:                 ui.NewSignal[uint64](0),
		topBranchRev:                 ui.NewSignal[uint64](0),
		codexQuotaResetRev:           ui.NewSignal[uint64](0),

		browserFullTabID:  ui.NewSignal(s.browserFull.tabID),
		themeWaveActive:   ui.NewSignal(s.themeWave.active),
		themeWaveProgress: ui.NewSignal[float32](0),
		themeSnapActive:   ui.NewSignal(false),
	}
	return s.rx
}

// initViewReactive binds view-scoped derived memos and watches once when s.view() mounts.
func (s *desktop) initViewReactive(c *ui.Context) {
	rx := s.rxInit()
	rx.bindViewContext(c)
	rx.viewBound = true
	rx.paletteMemo = ui.NewMemoFunc(func() palette {
		return s.computePalette(c)
	}, nil)
	rx.desktopDAGTree = ui.NewMemoFunc(s.desktopSidebarDAGTreeReactive, func(a, b sidebarDAGTree) bool { return reflect.DeepEqual(a, b) })
	rx.currentThread = ui.NewMemoFunc(func() currentThreadState {
		sel := rx.selected.Get()
		for _, t := range rx.threads.Get() {
			if t.ID == sel {
				return currentThreadState{Thread: t, Found: true}
			}
		}
		return currentThreadState{}
	}, func(a, b currentThreadState) bool {
		return a.Found == b.Found && reflect.DeepEqual(a.Thread, b.Thread)
	})

	type themeApplyKey struct {
		preset     string
		appearance string
		uiFont     string
		dark       bool
	}
	ui.Watch(func() themeApplyKey {
		preset := rx.theme.Get()
		appMode := rx.appearance.Get()
		uiFont := resolveUIFontStack(rx.uiFont.Get())
		var dark bool
		switch appMode {
		case "light":
			dark = false
		case "dark":
			dark = true
		default:
			dark = c.Theme().Dark
		}
		return themeApplyKey{preset: preset, appearance: appMode, uiFont: uiFont, dark: dark}
	}, func(k, prev themeApplyKey) {
		cfg := themeConfigForFont(k.preset, k.uiFont)
		switch k.appearance {
		case "light":
			c.SetTheme(cfg.Theme(false))
		case "dark":
			c.SetTheme(cfg.Theme(true))
		default:
			c.SetThemes(cfg.Theme(false), cfg.Theme(true))
		}
		themeKey := k.preset + "|" + boolStr(k.dark)
		if prev.preset != "" && (prev.preset != k.preset || prev.dark != k.dark) {
			rx.themeSnapActive.Set(true)
			c.After(64*time.Millisecond, func() {
				rx.themeSnapActive.Set(false)
			})
		}
		s.lastThemeKey = themeKey
		p := rx.paletteMemo.Peek()
		s.framePalette = p
		s.syncAppIcon(p, themeKey)
	})
}

func (rx *desktopSignals) bindViewContext(c *ui.Context) {
	rx.viewCtx = c
	ui.OnCleanup(func() {
		if rx.viewCtx == c {
			rx.viewCtx = nil
		}
	})
}

func (s *desktop) currentViewCtx() *ui.Context {
	if s == nil || s.rx == nil {
		return nil
	}
	return s.rx.viewCtx
}

func (s *desktop) windowNow() time.Time {
	if c := s.currentViewCtx(); c != nil {
		return c.Now()
	}
	return time.Now()
}

func boolStr(b bool) string {
	if b {
		return "true"
	}
	return "false"
}

// pal reads the active palette reactively (tracks theme/appearance/glass/wallpaper/font changes).
func (s *desktop) pal() palette {
	rx := s.rxInit()
	if rx.paletteMemo != nil {
		return rx.paletteMemo.Get()
	}
	return s.computePalette(nil)
}

// palPeek reads the active palette without subscribing (for Draw callbacks and handlers).
func (s *desktop) palPeek() palette {
	rx := s.rxInit()
	if rx.paletteMemo != nil {
		return rx.paletteMemo.Peek()
	}
	if s.framePalette.Text.IsSet() {
		return s.framePalette
	}
	return s.computePalette(nil)
}

// palColor creates a reactive style color getter bound to the active palette.
func (s *desktop) palColor(fn func(palette) style.Color) func() style.Color {
	return func() style.Color { return fn(s.pal()) }
}

// palStyle creates a reactive style.Dynamic attribute bound to the active palette.
func (s *desktop) palStyle(fn func(palette) style.Attr) style.Attr {
	return style.Dynamic(func() style.Attr { return fn(s.pal()) })
}

// trSig returns a reactive localized string getter that follows language changes.
func (s *desktop) trSig(en string) func() string {
	rx := s.rxInit()
	return func() string {
		_ = rx.language.Get()
		return s.tr(en)
	}
}

// trPairSig returns a reactive localized en/zh string getter that follows language changes.
func (s *desktop) trPairSig(en, zh string) func() string {
	rx := s.rxInit()
	return func() string {
		_ = rx.language.Get()
		return s.trPair(en, zh)
	}
}

// currentReactive returns the active thread reactively (tracks selection & threads).
func (s *desktop) currentReactive() (domain.Thread, bool) {
	rx := s.rxInit()
	if rx.currentThread != nil {
		st := rx.currentThread.Get()
		return st.Thread, st.Found
	}
	return s.current()
}

// --- Fine-grained desktop state setters (keep plain fields + signals in lockstep) ---

func (s *desktop) setSelected(id string) {
	s.selected = id
	s.rxInit().selected.Set(id)
}

func (s *desktop) setProject(id string) {
	s.project = id
	s.rxInit().project.Set(id)
}

func (s *desktop) setComposingNew(on bool) {
	s.composingNew = on
	s.rxInit().composingNew.Set(on)
}

func (s *desktop) setSettingsOpen(on bool) {
	s.settings = on
	s.rxInit().settings.Set(on)
}

func (s *desktop) setSettingsTab(tab int) {
	s.settingsTab = tab
	s.rxInit().settingsTab.Set(tab)
}

func (s *desktop) setPage(page int) {
	s.page = page
	s.rxInit().page.Set(page)
}

func (s *desktop) setWsExpanded(on bool) {
	s.wsExpanded = on
	s.rxInit().wsExpanded.Set(on)
}

func (s *desktop) setSubagentPanelOpen(on bool) {
	s.subagentPanelOpen = on
	s.rxInit().subagentPanelOpen.Set(on)
}

func (s *desktop) setSelectedSubagentID(id string) {
	s.selectedSubagentID = id
	s.rxInit().selectedSubagentID.Set(id)
}

func (s *desktop) setSubagentFilterAgent(agentID string) {
	s.subagentFilterAgent = agentID
	s.rxInit().subagentFilterAgent.Set(agentID)
}

func (s *desktop) setPaletteOpen(on bool) {
	s.paletteOpen = on
	s.rxInit().paletteOpen.Set(on)
}

func (s *desktop) setNeedsConfirm(on bool) {
	s.needsConfirm = on
	s.rxInit().needsConfirm.Set(on)
}

func (s *desktop) setReviewOpen(on bool) {
	s.reviewOpen = on
	s.rxInit().reviewOpen.Set(on)
}

func (s *desktop) setNarrowSidebarDrawerOpen(on bool) {
	s.narrowSidebarDrawerOpen = on
	s.rxInit().narrowSidebarDrawerOpen.Set(on)
}

func (s *desktop) setRailProjectFlyoutID(id string) {
	s.railProjectFlyoutID = id
	s.rxInit().railProjectFlyoutID.Set(id)
}

func (s *desktop) setConnected(on bool) {
	s.connected = on
	s.rxInit().connected.Set(on)
}

func (s *desktop) setStarting(on bool) {
	s.starting = on
	s.rxInit().starting.Set(on)
}

func (s *desktop) setNotice(msg string) {
	s.notice = msg
	s.rxInit().notice.Set(msg)
}

func (s *desktop) setHostName(name string) {
	s.hostName = name
	s.rxInit().hostName.Set(name)
}

func (s *desktop) setNarrowPage(page int) {
	s.narrowPage = page
	s.rxInit().narrowPage.Set(page)
}

func (s *desktop) setSearch(q string) {
	s.search = q
	s.rxInit().search.Set(q)
}

func (s *desktop) requestSearchFocus() {
	s.searchFocus = true
	bumpU64(s.rxInit().searchFocusRev)
}

func (s *desktop) setFilterMenuOpen(on bool) {
	s.filterMenuOpen = on
	s.rxInit().filterMenuOpen.Set(on)
}

func (s *desktop) setProjectFilterQuery(q string) {
	s.projectFilterQuery = q
	s.rxInit().projectFilterQuery.Set(q)
}

func (s *desktop) requestProjectFilterFocus() {
	s.projectFilterFocus = true
	bumpU64(s.rxInit().projectFilterFocusRev)
}

func (s *desktop) setFilterProject(val string) {
	s.filterProject = val
	s.rxInit().filterProject.Set(val)
}

func (s *desktop) setFilterActiveOnly(on bool) {
	s.filterActiveOnly = on
	s.rxInit().filterActiveOnly.Set(on)
}

func (s *desktop) setPaletteQuery(q string) {
	s.paletteQuery = q
	s.rxInit().paletteQuery.Set(q)
}

func (s *desktop) setPaletteIndex(idx int) {
	s.paletteIndex = idx
	s.rxInit().paletteIndex.Set(idx)
}

func (s *desktop) requestPaletteFocus() {
	s.paletteFocus = true
	bumpU64(s.rxInit().paletteFocusRev)
}

func (s *desktop) setQuotaCockpitOpen(on bool) {
	s.quotaCockpitOpen = on
	s.rxInit().quotaCockpitOpen.Set(on)
}

func (s *desktop) setImageViewerOpen(on bool) {
	s.imageViewer.open = on
	s.rxInit().imageViewerOpen.Set(on)
}

func (s *desktop) setHandoffOpen(on bool) {
	s.handoff.open = on
	s.rxInit().handoffOpen.Set(on)
}

func (s *desktop) setPickerOpen(on bool) {
	s.picker.open = on
	s.rxInit().pickerOpen.Set(on)
}

func (s *desktop) setBrowserFullTabID(id uint64) {
	s.browserFull.tabID = id
	s.rxInit().browserFullTabID.Set(id)
}

func (s *desktop) setNewModelPopOpen(on bool) {
	s.newModelPopOpen = on
	s.rxInit().newModelPopOpen.Set(on)
}

func (s *desktop) setModelPopOpen(on bool) {
	s.modelPopOpen = on
	s.rxInit().modelPopOpen.Set(on)
}

func (s *desktop) setNewEffortPopOpen(on bool) {
	s.newEffortPopOpen = on
	s.rxInit().newEffortPopOpen.Set(on)
}

func (s *desktop) setEffortPopOpen(on bool) {
	s.effortPopOpen = on
	s.rxInit().effortPopOpen.Set(on)
}

func (s *desktop) setNewSpeedPopOpen(on bool) {
	s.newSpeedPopOpen = on
	s.rxInit().newSpeedPopOpen.Set(on)
}

func (s *desktop) setSpeedPopOpen(on bool) {
	s.speedPopOpen = on
	s.rxInit().speedPopOpen.Set(on)
}

func (s *desktop) setNewProjectMenuOpen(on bool) {
	s.newProjectMenuOpen = on
	s.rxInit().newProjectMenuOpen.Set(on)
}

func (s *desktop) setNewPermMenuOpen(on bool) {
	s.newPermMenuOpen = on
	s.rxInit().newPermMenuOpen.Set(on)
}

func (s *desktop) setNewWorkspaceMenuOpen(on bool) {
	s.newWorkspaceMenuOpen = on
	s.rxInit().newWorkspaceMenuOpen.Set(on)
}

func (s *desktop) setComposerPermMenuOpen(on bool) {
	s.composerPermMenuOpen = on
	s.rxInit().composerPermMenuOpen.Set(on)
}

func (s *desktop) setComposerSpeedMenuOpen(on bool) {
	s.composerSpeedMenuOpen = on
	s.rxInit().composerSpeedMenu.Set(on)
}

func (s *desktop) setQuotaPopOpen(on bool) {
	s.quotaPopOpen = on
	s.rxInit().quotaPopOpen.Set(on)
}

func (s *desktop) setStatsPopOpen(on bool) {
	s.statsPopOpen = on
	s.rxInit().statsPopOpen.Set(on)
}

func (s *desktop) setContextPopOpen(on bool) {
	s.contextPopOpen = on
	s.rxInit().contextPopOpen.Set(on)
}

func (s *desktop) setModeMenuOpen(on bool) {
	s.modeMenuOpen = on
	s.rxInit().modeMenuOpen.Set(on)
}

func (s *desktop) setSidebarProjCollapsed(key string, on bool) {
	if s.sidebarProjCollapsed == nil {
		s.sidebarProjCollapsed = make(map[string]bool)
	}
	s.sidebarProjCollapsed[key] = on
	if on {
		s.rxInit().sidebarProjCollapsed.Add(key)
	} else {
		s.rxInit().sidebarProjCollapsed.Delete(key)
	}
}

func (s *desktop) isSidebarProjCollapsed(key string) bool {
	return s.rxInit().sidebarProjCollapsed.Has(key)
}

func (s *desktop) toggleSidebarProjCollapsed(key string) {
	s.setSidebarProjCollapsed(key, !s.sidebarProjCollapsed[key])
}

func (s *desktop) setSidebarProjExpandedAll(key string, on bool) {
	if s.sidebarProjExpandedAll == nil {
		s.sidebarProjExpandedAll = make(map[string]bool)
	}
	s.sidebarProjExpandedAll[key] = on
	if on {
		s.rxInit().sidebarProjExpandedAll.Add(key)
	} else {
		s.rxInit().sidebarProjExpandedAll.Delete(key)
	}
}

func (s *desktop) isSidebarProjExpandedAll(key string) bool {
	return s.rxInit().sidebarProjExpandedAll.Has(key)
}

func (s *desktop) toggleSidebarProjExpandedAll(key string) {
	s.setSidebarProjExpandedAll(key, !s.sidebarProjExpandedAll[key])
}

func (s *desktop) setCollapsed(key string, on bool) {
	if s.collapsed == nil {
		s.collapsed = make(map[string]bool)
	}
	s.collapsed[key] = on
	if on {
		s.rxInit().collapsed.Add(key)
	} else {
		s.rxInit().collapsed.Delete(key)
	}
}

func (s *desktop) isCollapsed(key string) bool {
	return s.rxInit().collapsed.Has(key)
}

func (s *desktop) toggleCollapsed(key string) {
	s.setCollapsed(key, !s.collapsed[key])
}

func (s *desktop) syncSidebarDrag(active bool, rawW float32) {
	s.sidebarDragActive = active
	s.sidebarDragRawW = rawW
	rx := s.rxInit()
	rx.sidebarDragActive.Set(active)
	rx.sidebarDragRawW.Set(rawW)
}

func (s *desktop) syncWsDrag(active bool, rawMainW float32) {
	s.wsDragActive = active
	s.wsDragRawMainW = rawMainW
	rx := s.rxInit()
	rx.wsDragActive.Set(active)
	rx.wsDragRawMainW.Set(rawMainW)
}

func (s *desktop) syncBottomDrag(active bool) {
	s.bottomDragActive = active
	s.termSplitActive = active
	s.rxInit().bottomDragActive.Set(active)
}

func (s *desktop) stageAnimActive() bool {
	return s.rxInit().stageAnimActive.Get()
}

func (s *desktop) setStageAnimActive(active bool) {
	s.workbench.stageAnim.active = active
	s.rxInit().stageAnimActive.Set(active)
}

func (s *desktop) bumpSessionSwitchGen() {
	s.sessionSwitchGen++
	s.rxInit().sessionSwitchGen.Set(s.sessionSwitchGen)
}

func (s *desktop) bumpPanelReset() {
	s.panelResetAnim = true
	bumpU64(s.rxInit().panelResetRev)
}

func (s *desktop) bumpConfirm()  { bumpU64(s.rxInit().confirmRev) }
func (s *desktop) bumpTitleGen() { bumpU64(s.rxInit().titleGenRev) }

// --- Fine-grained preference setters ---

func (s *desktop) setThemePref(theme string) {
	s.prefs.Theme = theme
	s.rxInit().theme.Set(theme)
	s.persistLayout()
}

func (s *desktop) setAppearancePref(app string) {
	s.prefs.Appearance = app
	s.rxInit().appearance.Set(app)
	s.persistLayout()
}

func (s *desktop) setLanguagePref(lang string) {
	s.prefs.Language = lang
	s.rxInit().language.Set(lang)
	s.persistLayout()
}

func (s *desktop) setUIFontPref(font string) {
	s.prefs.UIFont = font
	s.rxInit().uiFont.Set(font)
	s.persistLayout()
}

func (s *desktop) setCodeFontPref(font string) {
	s.prefs.CodeFont = font
	s.rxInit().codeFont.Set(font)
	s.persistLayout()
}

func (s *desktop) setChatFontSizePref(sz int) {
	s.prefs.ChatFontSize = sz
	s.rxInit().chatFontSize.Set(sz)
	s.persistLayout()
}

func (s *desktop) setReduceMotionPref(on bool) {
	s.prefs.ReduceMotion = on
	s.rxInit().reduceMotion.Set(on)
	s.persistLayout()
}

func (s *desktop) setGlassTransparencyPref(v int) {
	s.prefs.setGlassTransparency(v)
	s.rxInit().glassTransparency.Set(s.prefs.glassTransparency())
	s.persistLayout()
}

func (s *desktop) setWallpaperPref(wp string) {
	s.prefs.Wallpaper = wp
	s.rxInit().wallpaper.Set(wp)
	s.persistLayout()
}

func (s *desktop) setWallpaperBlurPref(v int) {
	s.prefs.setWallpaperBlur(v)
	s.rxInit().wallpaperBlur.Set(s.prefs.wallpaperBlur())
	s.persistLayout()
}

func (s *desktop) setWallpaperTextClarityPref(v int) {
	s.prefs.setWallpaperTextClarity(v)
	s.rxInit().wallpaperTextClarity.Set(s.prefs.wallpaperTextClarity())
	s.persistLayout()
}

func (s *desktop) setWallpaperFitPref(fit string) {
	s.prefs.WallpaperFit = fit
	s.rxInit().wallpaperFit.Set(s.prefs.wallpaperFit())
	s.persistLayout()
}

func (s *desktop) setSidebarWidth(w float32) {
	w = clampSidebarWidth(w)
	s.prefs.Sidebar = w
	s.rxInit().sidebarW.Set(w)
}

func (s *desktop) setSidebarHidden(hidden bool) {
	s.prefs.SidebarHidden = hidden
	s.rxInit().sidebarHidden.Set(hidden)
	s.persistLayout()
}

func (s *desktop) setShowWorkspace(on bool) {
	s.prefs.ShowWorkspace = on
	s.rxInit().showWorkspace.Set(on)
	s.persistLayout()
}

func (s *desktop) setShowChecks(on bool) {
	s.prefs.ShowChecks = on
	s.rxInit().showChecks.Set(on)
	s.persistLayout()
}

func (s *desktop) setBottomTab(tab int) {
	s.prefs.BottomTab = tab
	s.rxInit().bottomTab.Set(tab)
	s.persistLayout()
}

func (s *desktop) setMainPct(pct float32) {
	s.prefs.Main = pct
	s.rxInit().mainPct.Set(pct)
}

func (s *desktop) setTerminalSplit(pct float32) {
	s.prefs.TerminalSplit = pct
	s.rxInit().terminalSplit.Set(pct)
}

func (s *desktop) setDiffSplit(on bool) {
	s.prefs.DiffSplit = on
	s.rxInit().diffSplit.Set(on)
	s.persistLayout()
}

func (s *desktop) setSettledCollapsed(on bool) {
	s.prefs.SettledCollapsed = on
	s.rxInit().settledCollapsed.Set(on)
	s.persistLayout()
}

func (s *desktop) setProjectsCollapsed(on bool) {
	s.prefs.ProjectsCollapsed = on
	s.rxInit().projectsCollapsed.Set(on)
	s.persistLayout()
}

// --- Fine-grained bump helpers for compound subsystem updates ---

func bumpU64(sig *ui.Signal[uint64]) {
	sig.Set(sig.Peek() + 1)
}

func (s *desktop) bumpPrefs()           { bumpU64(s.rxInit().prefsRev) }
func (s *desktop) bumpTopToast()        { bumpU64(s.rxInit().topToastRev) }
func (s *desktop) bumpWallpaperLoaded() { bumpU64(s.rxInit().wallpaperLoadedRev) }
func (s *desktop) bumpUsage()           { bumpU64(s.rxInit().usageRev) }
func (s *desktop) bumpSettings()        { bumpU64(s.rxInit().settingsRev) }
func (s *desktop) bumpProbes()          { bumpU64(s.rxInit().probesRev) }
func (s *desktop) bumpExt()             { bumpU64(s.rxInit().extRev) }
func (s *desktop) bumpComputer()        { bumpU64(s.rxInit().computerRev) }
func (s *desktop) bumpUpdater()         { bumpU64(s.rxInit().updaterRev) }
func (s *desktop) bumpDesktopNotify()   { bumpU64(s.rxInit().desktopNotifyRev) }
func (s *desktop) bumpRelay()           { bumpU64(s.rxInit().relayRev) }
func (s *desktop) bumpCLITerm()         { bumpU64(s.rxInit().cliTermRev) }
func (s *desktop) bumpMP()              { bumpU64(s.rxInit().mpRev) }
func (s *desktop) bumpArchived()        { bumpU64(s.rxInit().archivedRev) }
func (s *desktop) bumpWorkbench()       { bumpU64(s.rxInit().workbenchRev) }
func (s *desktop) bumpTopBranch()       { bumpU64(s.rxInit().topBranchRev) }
func (s *desktop) bumpCodexQuotaReset() { bumpU64(s.rxInit().codexQuotaResetRev) }
func (s *desktop) bumpImageViewer()     { bumpU64(s.rxInit().imageViewerRev) }
func (s *desktop) bumpHandoff()         { bumpU64(s.rxInit().handoffRev) }
func (s *desktop) bumpPicker()          { bumpU64(s.rxInit().pickerRev) }

func (s *desktop) bumpSandbox() {
	rev := s.rxInit().sandboxRev
	rev.Set(rev.Peek() + 1)
}

func sameThreadExcludingDraft(a, b domain.Thread) bool {
	a.Draft, b.Draft = "", ""
	a.DraftDelegations, b.DraftDelegations = nil, nil
	return reflect.DeepEqual(a, b)
}

func (s *desktop) syncSnapshotSignals(prev, next domain.Snapshot) {
	rx := s.rxInit()
	changed := false
	if !slices.EqualFunc(prev.Projects, next.Projects, func(a, b domain.Project) bool {
		return a.ID == b.ID && a.Name == b.Name && a.Path == b.Path && a.GitRoot == b.GitRoot &&
			a.Archived == b.Archived && a.Pinned == b.Pinned && a.DefaultRuntime == b.DefaultRuntime &&
			a.DefaultModel == b.DefaultModel && a.DefaultEffort == b.DefaultEffort && a.Icon == b.Icon &&
			a.WorkspaceMode == b.WorkspaceMode
	}) {
		rx.projects.Set(next.Projects)
		changed = true
	}
	if !slices.EqualFunc(prev.Threads, next.Threads, sameThreadExcludingDraft) {
		rx.threads.Set(next.Threads)
		changed = true
	}
	if !slices.EqualFunc(prev.Runs, next.Runs, sameTimelineRun) {
		rx.runs.Set(next.Runs)
		rx.runsRev.Set(s.runsRevision)
		changed = true
	}
	if !slices.Equal(prev.Approvals, next.Approvals) {
		rx.approvals.Set(next.Approvals)
		changed = true
	}
	if !slices.Equal(prev.Tasks, next.Tasks) {
		rx.tasks.Set(next.Tasks)
		changed = true
	}
	if changed || prev.BrowserRevision != next.BrowserRevision {
		bumpU64(rx.snapshotRev)
	}
}

// --- Per-session fine-grained signals ---

func (v *sessionView) rxInit() *sessionSignals {
	if v.rx != nil {
		return v.rx
	}
	if v.timelineScroll == nil {
		v.timelineScroll = ui.NewScrollState()
	}
	exp := ui.NewSet[string]()
	for k, on := range v.expanded {
		if on {
			exp.Add(k)
		}
	}
	navHighlightKey := ui.NewSignal("")
	v.rx = &sessionSignals{
		draft:                 ui.NewSignal(v.draft),
		sending:               ui.NewSignal(v.sending),
		attachments:           ui.NewSignalFunc(v.attachments, nil),
		skills:                ui.NewSignalFunc(v.skills, nil),
		delegations:           ui.NewSignalFunc(v.delegations, nil),
		annotations:           ui.NewSignalFunc(v.annotations, nil),
		annotationsPopOpen:    ui.NewSignal(v.annotationsPopOpen),
		activeAnnotationPinID: ui.NewSignal(v.activeAnnotationPinID),
		historyRev:            ui.NewSignal(v.historyRevision),
		streamRev:             ui.NewSignal(v.streamRevision),
		timelineLoaded:        ui.NewSignal(v.timelineLoaded),
		older:                 ui.NewSignal(v.older),
		fetching:              ui.NewSignal(v.fetching),
		expanded:              exp,
		planCapsuleOpen:       ui.NewSignal(v.planCapsuleOpen),
		queueCollapsed:        ui.NewSignal(v.queueCollapsed),
		editingQueueID:        ui.NewSignal(v.editingQueueID),
		editingQueueDraft:     ui.NewSignal(v.editingQueueDraft),
		asyncAsksRev:          ui.NewSignal[uint64](0),
		slashMenuRev:          ui.NewSignal[uint64](0),
		mentionMenuRev:        ui.NewSignal[uint64](0),
		subagentsRev:          ui.NewSignal[uint64](0),
		liveGraceRev:          ui.NewSignal[uint64](0),
		navHighlightKey:       navHighlightKey,
		navHighlightSel:       ui.NewSelector[string](navHighlightKey),
		entryText:             make(map[string]*ui.Signal[string], 16),
		entryDone:             make(map[string]*ui.Signal[bool], 16),
		entryData:             make(map[string]*ui.Signal[domain.Entry], 16),
	}
	return v.rx
}

func (v *sessionView) setDraft(text string) {
	v.draft = text
	v.rxInit().draft.Set(text)
}

func (v *sessionView) setSending(on bool) {
	v.sending = on
	v.rxInit().sending.Set(on)
}

func (v *sessionView) setPlanCapsuleOpen(on bool) {
	v.planCapsuleOpen = on
	v.rxInit().planCapsuleOpen.Set(on)
}

func (v *sessionView) setQueueCollapsed(on bool) {
	v.queueCollapsed = on
	v.rxInit().queueCollapsed.Set(on)
}

func (v *sessionView) setEditingQueue(id, draft string) {
	v.editingQueueID = id
	v.editingQueueDraft = draft
	rx := v.rxInit()
	rx.editingQueueID.Set(id)
	rx.editingQueueDraft.Set(draft)
}

func (v *sessionView) setExpanded(key string, on bool) {
	if v.expanded == nil {
		v.expanded = make(map[string]bool)
	}
	v.expanded[key] = on
	if on {
		v.rxInit().expanded.Add(key)
	} else {
		v.rxInit().expanded.Delete(key)
	}
}

func (v *sessionView) isExpanded(key string) bool {
	return v.rxInit().expanded.Has(key)
}

func (v *sessionView) toggleExpanded(key string) {
	v.setExpanded(key, !v.expanded[key])
}

func (v *sessionView) entryTextSig(id, initial string) *ui.Signal[string] {
	rx := v.rxInit()
	if sig, ok := rx.entryText[id]; ok {
		return sig
	}
	sig := ui.NewSignal(initial)
	rx.entryText[id] = sig
	return sig
}

func (v *sessionView) entryDoneSig(id string, initial bool) *ui.Signal[bool] {
	rx := v.rxInit()
	if sig, ok := rx.entryDone[id]; ok {
		return sig
	}
	sig := ui.NewSignal(initial)
	rx.entryDone[id] = sig
	return sig
}

func (v *sessionView) entryDataSig(e domain.Entry) *ui.Signal[domain.Entry] {
	rx := v.rxInit()
	if sig, ok := rx.entryData[e.ID]; ok {
		return sig
	}
	sig := ui.NewSignalFunc(e, sameTimelineEntry)
	rx.entryData[e.ID] = sig
	return sig
}

// syncTimelineSignals pushes history/streaming deltas into per-entry fine-grained signals
// and session revision signals.
func (v *sessionView) syncTimelineSignals(activeRunID string) {
	rx := v.rxInit()
	for _, e := range v.history {
		if sig, ok := rx.entryText[e.ID]; ok {
			sig.Set(e.Text)
		}
		if sig, ok := rx.entryDone[e.ID]; ok {
			lowSt := strings.ToLower(strings.TrimSpace(e.Status))
			done := activeRunID == "" || e.RunID != activeRunID ||
				lowSt == "completed" || lowSt == "failed" || lowSt == "interrupted" || lowSt == "cancelled"
			if !done && e.Kind == "reasoning" {
				done = !isReasoningEntryLive(e, v.history, true)
			}
			sig.Set(done)
		}
		if sig, ok := rx.entryData[e.ID]; ok {
			sig.Set(e)
		}
	}
	rx.historyRev.Set(v.historyRevision)
	rx.streamRev.Set(v.streamRevision)
	rx.timelineLoaded.Set(v.timelineLoaded)
	rx.older.Set(v.older)
	rx.fetching.Set(v.fetching)
}

// --- Per-panel fine-grained signals ---

func (pv *panelView) rxInit() *panelSignals {
	if pv.rx != nil {
		return pv.rx
	}
	if pv.fileScroll == nil {
		pv.fileScroll = ui.NewScrollState()
	}
	if pv.changeScroll == nil {
		pv.changeScroll = ui.NewScrollState()
	}
	pv.rx = &panelSignals{
		fileFilter:     ui.NewSignal(pv.fileFilter),
		files:          ui.NewSignalFunc(pv.files, nil),
		changes:        ui.NewSignalFunc(pv.changes, nil),
		file:           ui.NewSignalFunc(pv.file, nil),
		mdPreview:      ui.NewSignal(pv.mdPreview),
		busy:           ui.NewSignal(pv.busy),
		loaded:         ui.NewSignal(pv.loaded),
		saving:         ui.NewSignal(pv.saving),
		listingChanges: ui.NewSignal(pv.listingChanges),
		issue:          ui.NewSignal(pv.issue),
		diffRev:        ui.NewSignal[uint64](0),
		terminalRev:    ui.NewSignal[uint64](0),
		browserRev:     ui.NewSignal[uint64](0),
		ghRev:          ui.NewSignal[uint64](0),
		gitLogRev:      ui.NewSignal[uint64](0),
	}
	return pv.rx
}

func (pv *panelView) bumpDiff()     { bumpU64(pv.rxInit().diffRev) }
func (pv *panelView) bumpTerminal() { bumpU64(pv.rxInit().terminalRev) }
func (pv *panelView) bumpBrowser()  { bumpU64(pv.rxInit().browserRev) }
func (pv *panelView) bumpGH()       { bumpU64(pv.rxInit().ghRev) }
func (pv *panelView) bumpGitLog()   { bumpU64(pv.rxInit().gitLogRev) }

type paletteValue interface {
	palette | func() palette
}

func readPalette[P paletteValue](v P) palette {
	switch x := any(v).(type) {
	case palette:
		return x
	case func() palette:
		if x != nil {
			return x()
		}
	}
	return palette{}
}

func readColor[C style.ColorValue](v C) style.Color {
	switch x := any(v).(type) {
	case style.Color:
		return x
	case func() style.Color:
		if x != nil {
			return x()
		}
	case *ui.Signal[style.Color]:
		if x != nil {
			return x.Get()
		}
	case *ui.Memo[style.Color]:
		if x != nil {
			return x.Get()
		}
	case ui.Reader[style.Color]:
		if x != nil {
			return x.Get()
		}
	}
	return style.Color{}
}

func readBool[B ui.BoolValue](v B) bool {
	switch x := any(v).(type) {
	case bool:
		return x
	case func() bool:
		if x == nil {
			return false
		}
		return x()
	case *ui.Signal[bool]:
		if x == nil {
			return false
		}
		return x.Get()
	case *ui.Memo[bool]:
		if x == nil {
			return false
		}
		return x.Get()
	case ui.Reader[bool]:
		if x == nil {
			return false
		}
		return x.Get()
	default:
		return false
	}
}

func readString[S ui.StringValue](v S) string {
	switch x := any(v).(type) {
	case string:
		return x
	case func() string:
		if x == nil {
			return ""
		}
		return x()
	case *ui.Signal[string]:
		if x == nil {
			return ""
		}
		return x.Get()
	case *ui.Memo[string]:
		if x == nil {
			return ""
		}
		return x.Get()
	case ui.Reader[string]:
		if x == nil {
			return ""
		}
		return x.Get()
	default:
		return ""
	}
}
