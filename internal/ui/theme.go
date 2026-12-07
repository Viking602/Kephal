package ui

import (
	"hash/crc32"
	"hash/fnv"
	"math"
	"strconv"
	"strings"
	"sync"
	"unicode"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
)

type themePreset struct {
	ID, Name, Swatch string
}

var themePresets = []themePreset{
	{ID: "spring-missive", Name: "FireFly", Swatch: "#24B3A2"},
	{ID: "nebula", Name: "Nebula Glass", Swatch: "#8b5cf6"},
	{ID: "graphite", Name: "Graphite", Swatch: "#2F2F2F"},
}

func isValidThemePreset(id string) bool {
	for _, pr := range themePresets {
		if pr.ID == id {
			return true
		}
	}
	return false
}

type palette struct {
	Dark   bool
	Nebula bool
	Spring bool
	Mono   bool

	Canvas        style.Color
	Bg2           style.Color
	Toolbar       style.Color
	ToolbarBorder style.Color

	Sidebar            style.Color
	SidebarBorder      style.Color
	SidebarControl     style.Color
	SidebarRowHover    style.Color
	SidebarRowSelected style.Color

	Surface        style.Color
	SurfaceRaised  style.Color
	PanelOpaque    style.Color
	SurfaceHover   style.Color
	SurfacePressed style.Color

	Border       style.Color
	BorderSubtle style.Color
	BorderStrong style.Color
	Focus        style.Color

	Text           style.Color
	TextMuted      style.Color
	TextSubtle     style.Color
	MultiplierText style.Color
	IconMuted      style.Color

	Accent        style.Color
	AccentFill    style.Color
	AccentFg      style.Color
	AccentSurface style.Color
	Accent2       style.Color
	Accent2Fill   style.Color

	Primary        style.Color
	PrimaryFill    style.Color
	PrimaryFg      style.Color
	PrimaryHover   style.Color
	PrimaryPressed style.Color

	MessageSurface style.Color
	MessageBorder  style.Color
	CodeBg         style.Color
	CodeBorder     style.Color

	Success        style.Color
	SuccessSurface style.Color
	Warning        style.Color
	WarningFill    style.Color
	WarningSurface style.Color
	Danger         style.Color
	DangerSurface  style.Color
	Info           style.Color
	InfoSurface    style.Color

	// V1 Breathing Trace (tool-calls-v3 §5.10) tokens
	RunAccent   style.Color // --st-run: #2563EB (light) / #60A5FA (dark)
	OkText      style.Color // --ok:     #047857 (light) / #34D399 (dark)
	DiffAdd     style.Color // --add:    #047857 (light) / #34D399 (dark)
	DiffDel     style.Color // --del:    #BE123C (light) / #FB7185 (dark)
	FailAccent  style.Color // --st-fail:#BE123C (light) / #F87171 (dark)
	WaitAccent  style.Color // --st-wait:#9A4A06 (light) / #FBBF24 (dark)
	HighlightBg style.Color // --hl:     rgba(37,99,235,.10) / rgba(96,165,250,.16)

	TerminalBg     style.Color
	TerminalFg     style.Color
	TerminalCursor style.Color

	Shadow style.Color

	UltraGrad [3]style.Color
	FocusGrad [3]style.Color
	SendGrad  [2]style.Color

	// GlassLevel controls user-adjustable glass transparency in [0, 1]
	// (0 = crisp opaque solid, 0.60 = default calibrated sweet spot, 1 = crystal clear).
	GlassLevel float32

	// Active wallpaper image, fit mode, independent background blur in [0, 1]
	// (0 = razor-sharp original image, 0.25 = default gentle soft focus, 1 = deep bokeh),
	// and foreground text clarity protection in [0, 1] (0 = original, 0.50 = default
	// contrast + adaptive glyph halo, 0.55..1 = progressive localized reading veil).
	Wallpaper            ui.ImageSource
	WallpaperFit         ui.Fit
	WallpaperBlur        float32
	WallpaperTextClarity float32
	wallpaperBlurScale   float32 // pixel-scale override when drawing into an explicit Retina ui.Canvas

	// Active resolved font stacks and chat reading size from client preferences.
	UIFont       string
	CodeFont     string
	ChatFontSize float32

	// ReduceMotion reflects both OS Preferences.ReduceMotion and s.prefs.ReduceMotion
	// so stateless helpers without a *desktop receiver respect reduced motion.
	ReduceMotion bool

	Transition        *ui.Transition
	TransitionAttr    style.Attr
	InstantTransition bool
}

func (p palette) hasWallpaper() bool {
	return p.Wallpaper != nil
}

type themeFontConfigKey struct {
	preset string
	uiFont string
}

var (
	themeConfigsOnce   sync.Once
	themeConfigs       map[string]*ltheme.Config
	themeFontConfigsMu sync.RWMutex
	themeFontConfigs   = map[themeFontConfigKey]*ltheme.Config{}
)

func textSelectionColor(p palette) style.Color {
	switch {
	case p.Mono && p.Dark:
		return style.RGBA(110, 146, 200, 0.28)
	case p.Mono:
		return style.RGBA(56, 78, 112, 0.22)
	case p.Nebula && !p.Spring && p.Dark:
		return style.RGBA(96, 165, 250, 0.34)
	case p.Nebula && !p.Spring && !p.Dark:
		return style.RGBA(79, 129, 255, 0.25)
	case p.Dark:
		return style.RGBA(96, 165, 250, 0.32)
	default:
		return style.RGBA(59, 130, 246, 0.24)
	}
}

const (
	// Unified 4-tier concentric corner radius scale across all floating shells, cards, controls, and badges.
	radiusShell   float32 = 14 // L0: Top command bar, floating sidebar/islands, Settings sheet, Model Picker, floating composer
	radiusCard    float32 = 12 // L1: Settings section groups, model cards, provider hero cards, changed-files card
	radiusControl float32 = 8  // L2: Buttons, search/text inputs, nav/session rows, filter/theme chips, preview tiles
	radiusBadge   float32 = 6  // L3: 24x24 capability icon tiles, compact footer chips, micro badges
	radiusPill    float32 = 999

	shellBorderInset float32 = 1
	radiusShellInner         = radiusShell - shellBorderInset

	// Global scrollbar geometry (DIPs): a slender 4px pill centered inside an 8px hit track.
	// While dragged, MyGo widens the thumb by +2px toward content (staying within the 8px track).
	scrollbarThumbWidth float32 = 4
	scrollbarTrackWidth float32 = 8
	// Dedicated clearance between scrollable content and the container's scrollbar edge so
	// overlay thumbs and their 8px hit track never cover cards, borders, switches, or buttons.
	scrollbarGutter        float32 = 12
	scrollbarCompactGutter float32 = 10
)

func themeScrollbarStyle(p palette) ui.ScrollbarStyle {
	var thumb, hover, active style.Color
	switch {
	case p.Dark:
		thumb = style.RGBA(255, 255, 255, 0.18)
		hover = style.RGBA(255, 255, 255, 0.34)
		active = style.RGBA(255, 255, 255, 0.52)
	case p.Mono:
		thumb = style.RGBA(32, 32, 36, 0.22)
		hover = style.RGBA(32, 32, 36, 0.40)
		active = style.RGBA(32, 32, 36, 0.58)
	case p.Spring:
		thumb = style.RGBA(48, 43, 36, 0.20)
		hover = style.RGBA(48, 43, 36, 0.38)
		active = style.RGBA(48, 43, 36, 0.56)
	default:
		thumb = style.RGBA(34, 28, 66, 0.18)
		hover = style.RGBA(34, 28, 66, 0.36)
		active = style.RGBA(34, 28, 66, 0.54)
	}
	return ui.ScrollbarStyle{
		TrackWidth: scrollbarTrackWidth,
		ThumbWidth: scrollbarThumbWidth,
		Radius:     scrollbarThumbWidth / 2,
		MinLength:  28,
		Track:      style.Transparent,
		Thumb:      thumb,
		Hover:      hover,
		Active:     active,
	}
}

func applyThemeConfigDefaults(cfg *ltheme.Config, lp, dp palette, uiFont string) {
	lt := cfg.Theme(false)
	dt := cfg.Theme(true)
	lt.Font = uiFont
	dt.Font = uiFont
	lt.Selection = textSelectionColor(lp)
	dt.Selection = textSelectionColor(dp)
	lightBar := themeScrollbarStyle(lp)
	darkBar := themeScrollbarStyle(dp)
	lt.Scrollbar = lightBar.Thumb
	lt.ScrollbarWidth = lightBar.ThumbWidth
	lt.ScrollbarStyle = lightBar
	dt.Scrollbar = darkBar.Thumb
	dt.ScrollbarWidth = darkBar.ThumbWidth
	dt.ScrollbarStyle = darkBar
}

func initThemeConfigs() {
	themeConfigsOnce.Do(func() {
		ensureAppFontsRegistered()
		themeConfigs = make(map[string]*ltheme.Config, len(themePresets))
		for _, preset := range themePresets {
			lp := resolvePalette(preset.ID, false, ui.Preferences{})
			dp := resolvePalette(preset.ID, true, ui.Preferences{})
			cfg := ltheme.NewConfig(lobeTokensFrom(lp), lobeTokensFrom(dp))
			applyThemeConfigDefaults(cfg, lp, dp, defaultUIFont)
			themeConfigs[preset.ID] = cfg
		}
	})
}

func themeConfigFor(preset string) *ltheme.Config {
	initThemeConfigs()
	if cfg, ok := themeConfigs[preset]; ok {
		return cfg
	}
	return themeConfigs["spring-missive"]
}

func themeConfigForFont(preset, uiFont string) *ltheme.Config {
	initThemeConfigs()
	if !isValidThemePreset(preset) {
		preset = "spring-missive"
	}
	if uiFont == "" || uiFont == defaultUIFont {
		return themeConfigFor(preset)
	}
	key := themeFontConfigKey{preset: preset, uiFont: uiFont}
	themeFontConfigsMu.RLock()
	cfg, ok := themeFontConfigs[key]
	themeFontConfigsMu.RUnlock()
	if ok {
		return cfg
	}
	themeFontConfigsMu.Lock()
	defer themeFontConfigsMu.Unlock()
	if cfg, ok = themeFontConfigs[key]; ok {
		return cfg
	}
	lp := resolvePalette(preset, false, ui.Preferences{})
	dp := resolvePalette(preset, true, ui.Preferences{})
	cfg = ltheme.NewConfig(lobeTokensFrom(lp), lobeTokensFrom(dp))
	applyThemeConfigDefaults(cfg, lp, dp, uiFont)
	themeFontConfigs[key] = cfg
	return cfg
}

func lobeTokensFrom(p palette) ltheme.Tokens {
	var tk ltheme.Tokens
	elevated := p.PanelOpaque
	if elevated.A == 0 {
		elevated = p.SurfaceRaised
	}
	if p.Dark {
		tk = *ltheme.Dark()
		tk.BgBase = p.Canvas
		tk.BgLayout = p.Canvas
		if p.Nebula {
			tk.BgContainer = elevated
		} else {
			tk.BgContainer = p.SurfaceRaised
		}
		tk.BgContainerSecondary = p.Sidebar
		tk.BgElevated = elevated
		tk.Border = p.BorderStrong
		tk.BorderSecondary = p.Border
		tk.Split = p.BorderSubtle
		tk.Fill = style.RGBA(255, 255, 255, 0.14)
		tk.FillSecondary = style.RGBA(255, 255, 255, 0.09)
		tk.FillTertiary = style.RGBA(255, 255, 255, 0.055)
		tk.FillQuaternary = style.RGBA(255, 255, 255, 0.03)
	} else {
		tk = *ltheme.Light()
		tk.BgBase = p.Canvas
		tk.BgLayout = p.Sidebar
		if p.Nebula {
			tk.BgContainer = elevated
		} else {
			tk.BgContainer = p.SurfaceRaised
		}
		tk.BgContainerSecondary = p.Sidebar
		tk.BgElevated = elevated
		tk.Border = p.BorderStrong
		tk.BorderSecondary = p.Border
		tk.Split = p.BorderSubtle
		if p.Mono {
			tk.Fill = style.RGBA(24, 24, 28, 0.068)
			tk.FillSecondary = style.RGBA(24, 24, 28, 0.045)
			tk.FillTertiary = style.RGBA(24, 24, 28, 0.028)
			tk.FillQuaternary = style.RGBA(24, 24, 28, 0.016)
		} else if p.Spring {
			tk.Fill = style.RGBA(35, 41, 53, 0.095)
			tk.FillSecondary = style.RGBA(35, 41, 53, 0.06)
			tk.FillTertiary = style.RGBA(35, 41, 53, 0.038)
			tk.FillQuaternary = style.RGBA(35, 41, 53, 0.022)
		} else if p.Nebula {
			tk.Fill = style.RGBA(34, 26, 82, 0.12)
			tk.FillSecondary = style.RGBA(34, 26, 82, 0.08)
			tk.FillTertiary = style.RGBA(34, 26, 82, 0.05)
			tk.FillQuaternary = style.RGBA(34, 26, 82, 0.03)
		} else {
			tk.Fill = style.RGBA(18, 18, 28, 0.12)
			tk.FillSecondary = style.RGBA(18, 18, 28, 0.075)
			tk.FillTertiary = style.RGBA(18, 18, 28, 0.045)
			tk.FillQuaternary = style.RGBA(18, 18, 28, 0.025)
		}
	}
	tk.Dark = p.Dark
	primFill := p.PrimaryFill
	if primFill.A == 0 {
		primFill = p.Primary
	}
	tk.Primary = primFill
	tk.PrimaryHover = p.PrimaryHover
	tk.PrimaryActive = p.PrimaryPressed
	tk.PrimaryForeground = p.PrimaryFg
	tk.PrimaryBg = p.AccentSurface
	tk.PrimaryBorder = p.Accent.Alpha(0.35)

	tk.Text = p.Text
	tk.TextHeading = p.Text
	tk.TextLabel = p.Text
	tk.TextSecondary = p.TextMuted
	tk.TextTertiary = p.TextSubtle
	tk.TextDescription = p.TextMuted
	tk.TextPlaceholder = p.TextSubtle
	tk.Icon = p.IconMuted
	tk.IconHover = p.Text

	tk.Info = p.Accent
	tk.InfoText = p.Accent
	tk.InfoHover = p.Accent.Mix(p.Text, 0.2)
	tk.InfoActive = p.Accent
	tk.InfoBg = p.AccentSurface
	tk.InfoFillTertiary = p.AccentSurface
	tk.InfoFillQuaternary = p.Accent.Alpha(0.08)
	tk.Link = p.Accent
	tk.LinkHover = p.Accent.Mix(p.Text, 0.18)

	tk.Success = p.Success
	tk.SuccessText = p.Success
	tk.SuccessBg = p.SuccessSurface
	tk.SuccessFillTertiary = p.SuccessSurface
	tk.SuccessFillQuaternary = p.Success.Alpha(0.08)

	tk.Warning = p.Warning
	tk.WarningText = p.Warning
	tk.WarningBg = p.WarningSurface
	tk.WarningFillTertiary = p.WarningSurface
	tk.WarningFillQuaternary = p.Warning.Alpha(0.08)

	tk.Error = p.Danger
	tk.ErrorText = p.Danger
	tk.ErrorBg = p.DangerSurface
	tk.ErrorFillTertiary = p.DangerSurface
	tk.ErrorFillQuaternary = p.Danger.Alpha(0.08)

	tk.BorderRadius = radiusControl
	tk.BorderRadiusLG = radiusCard
	tk.BorderRadiusSM = radiusBadge
	tk.BorderRadiusXS = 4
	return tk
}

func (s *desktop) isDark() bool {
	rx := s.rxInit()
	switch rx.appearance.Get() {
	case "dark":
		return true
	case "light":
		return false
	default:
		if c := s.currentViewCtx(); c != nil {
			if base := c.Theme(); base != nil {
				return base.Dark
			}
		}
		return true
	}
}

func (s *desktop) computePalette(c *ui.Context) palette {
	rx := s.rxInit()
	if c == nil {
		c = s.currentViewCtx()
	}
	var sysPrefs ui.Preferences
	if c != nil {
		sysPrefs = c.Preferences()
	}
	preset := rx.theme.Get()
	dark := s.isDark()
	uiFont := resolveUIFontStack(rx.uiFont.Get())
	codeFont := resolveCodeFontStack(rx.codeFont.Get())
	chatSz := float32(normalizeChatFontSize(rx.chatFontSize.Get()))
	reduceMotion := sysPrefs.ReduceMotion || rx.reduceMotion.Get()
	glassLevel := float32(clampGlassTransparency(rx.glassTransparency.Get())) / 100.0
	_ = rx.wallpaper.Get()
	_ = rx.wallpaperLoadedRev.Get()
	wpImg, wpFit := s.resolveActiveWallpaper()
	wpBlur := float32(clampWallpaperBlur(rx.wallpaperBlur.Get())) / 100.0
	wpClarity := float32(0)
	if wpImg != nil && !sysPrefs.ReduceTransparency && !glassIsSolid(glassLevel) {
		wpClarity = float32(clampWallpaperTextClarity(rx.wallpaperTextClarity.Get())) / 100.0
	}
	p := resolvePalette(preset, dark, sysPrefs)
	p.ReduceMotion = reduceMotion
	p.UIFont = uiFont
	p.CodeFont = codeFont
	p.ChatFontSize = chatSz
	p.GlassLevel = glassLevel
	p.Wallpaper, p.WallpaperFit = wpImg, wpFit
	p.WallpaperBlur = wpBlur
	p.WallpaperTextClarity = wpClarity
	p = applyWallpaperTextContrast(p)
	instant := rx.themeSnapActive.Get() || rx.themeWaveActive.Get() || s.themeSnapFrames > 0 || s.themeWave.active
	if instant {
		p.InstantTransition = true
		p.Transition = nil
		p.TransitionAttr = style.Attr{}
	} else {
		p.Transition = uiButtonTransition
		p.TransitionAttr = ui.Animate(uiButtonTransition)
	}
	return p
}

func (s *desktop) applyTheme() (*ltheme.Tokens, palette) {
	c := ui.Current()
	if rx := s.rxInit(); rx.viewCtx == nil {
		rx.bindViewContext(c)
	}
	p := s.pal()
	cfg := themeConfigForFont(s.prefs.Theme, p.UIFont)
	c.SetTheme(cfg.Theme(p.Dark))
	themeKey := s.prefs.Theme + "|" + strconv.FormatBool(p.Dark)
	s.lastThemeKey = themeKey
	s.syncAppIcon(p, themeKey)
	s.framePalette = p
	return ltheme.TokensOf(), p
}

func resolvePalette(preset string, dark bool, prefs ui.Preferences) palette {
	if !isValidThemePreset(preset) {
		preset = "spring-missive"
	}
	var p palette
	p.Dark = dark
	if dark {
		p = palette{
			Dark:               true,
			Canvas:             style.Hex("#0e0e11"),
			Bg2:                style.Hex("#0e0e11"),
			Toolbar:            style.Hex("#0e0e11"),
			ToolbarBorder:      style.Hex("#1e1e26"),
			Sidebar:            style.Hex("#0a0a0d"),
			SidebarBorder:      style.Hex("#1b1b22"),
			SidebarControl:     style.Hex("#15151a"),
			SidebarRowHover:    style.Hex("#141419"),
			SidebarRowSelected: style.Hex("#1a1a21"),
			Surface:            style.Hex("#141419"),
			SurfaceRaised:      style.Hex("#18181f"),
			PanelOpaque:        style.Hex("#18181f"),
			SurfaceHover:       style.Hex("#202028"),
			SurfacePressed:     style.Hex("#292933"),
			Border:             style.Hex("#24242d"),
			BorderSubtle:       style.Hex("#1b1b22"),
			BorderStrong:       style.Hex("#343440"),
			Text:               style.Hex("#f4f4f5"),
			TextMuted:          style.Hex("#a1a1aa"),
			TextSubtle:         style.Hex("#6b6b76"),
			MultiplierText:     style.Hex("#55507A"),
			IconMuted:          style.Hex("#858592"),
			Accent:             style.Hex("#7c8dff"),
			AccentFill:         style.Hex("#7c8dff"),
			AccentFg:           style.Hex("#ffffff"),
			Accent2:            style.Hex("#F472B6"),
			Accent2Fill:        style.Hex("#F472B6"),
			Primary:            style.Hex("#fafafa"),
			PrimaryFill:        style.Hex("#fafafa"),
			PrimaryFg:          style.Hex("#0e0e11"),
			PrimaryHover:       style.Hex("#e4e4e7"),
			PrimaryPressed:     style.Hex("#d4d4d8"),
			MessageSurface:     style.Hex("#16161c"),
			MessageBorder:      style.Hex("#24242d"),
			CodeBg:             style.Hex("#0b0b0e"),
			CodeBorder:         style.Hex("#202028"),
			Success:            style.Hex("#34d399"),
			Warning:            style.Hex("#fbbf24"),
			WarningFill:        style.Hex("#fbbf24"),
			Danger:             style.Hex("#f87171"),
			Info:               style.Hex("#60a5fa"),
			TerminalBg:         style.Hex("#08080b"),
			TerminalFg:         style.Hex("#ececef"),
			Shadow:             style.RGBA(0, 0, 0, 0.48),
			UltraGrad:          [3]style.Color{style.Hex("#8B5CF6"), style.Hex("#F472B6"), style.Hex("#FBBF24")},
			FocusGrad:          [3]style.Color{style.Hex("#8B5CF6"), style.Hex("#22D3EE"), style.Hex("#F472B6")},
			SendGrad:           [2]style.Color{style.Hex("#8B5CF6"), style.Hex("#22D3EE")},
		}
		switch preset {
		case "spring-missive":
			p.Nebula = true
			p.Spring = true
			p.Canvas = style.Hex("#121626")
			p.Bg2 = style.Hex("#161D32")
			p.Toolbar = style.RGBA(18, 23, 39, 0.78)
			p.ToolbarBorder = style.RGBA(255, 255, 255, 0.08)
			p.Sidebar = style.RGBA(17, 22, 37, 0.88)
			p.SidebarBorder = style.RGBA(255, 255, 255, 0.075)
			p.SidebarControl = style.RGBA(255, 255, 255, 0.055)
			p.SidebarRowHover = style.RGBA(255, 255, 255, 0.065)
			p.SidebarRowSelected = style.RGBA(36, 143, 131, 0.12)
			p.Surface = style.RGBA(255, 255, 255, 0.05)
			p.SurfaceRaised = style.RGBA(255, 255, 255, 0.08)
			p.PanelOpaque = style.Hex("#181E32")
			p.SurfaceHover = style.RGBA(255, 255, 255, 0.095)
			p.SurfacePressed = style.RGBA(255, 255, 255, 0.14)
			p.Border = style.RGBA(255, 255, 255, 0.09)
			p.BorderSubtle = style.RGBA(255, 255, 255, 0.055)
			p.BorderStrong = style.RGBA(203, 178, 125, 0.18)
			p.Text = style.Hex("#E1E1DC")
			p.TextMuted = style.Hex("#B1BACD")
			p.TextSubtle = style.Hex("#A1ADC4")
			p.MultiplierText = p.TextSubtle
			p.IconMuted = style.Hex("#9EA8BE")
			p.Primary = style.Hex("#4AC2B2")
			p.PrimaryFill = style.Hex("#248F83")
			p.PrimaryFg = style.Hex("#FFFFFF")
			p.PrimaryHover = style.Hex("#2DA496")
			p.PrimaryPressed = style.Hex("#1D7A70")
			p.Accent = style.Hex("#4AC2B2")
			p.AccentFill = style.Hex("#248F83")
			p.AccentFg = style.Hex("#FFFFFF")
			p.Accent2 = style.Hex("#CBB27D")
			p.Accent2Fill = style.Hex("#BA9F68")
			p.Warning = style.Hex("#DFBA78")
			p.WarningFill = style.Hex("#CCA561")
			p.Success = style.Hex("#4CC39B")
			p.Danger = style.Hex("#DF7690")
			p.Info = style.Hex("#8391E8")
			p.MessageSurface = style.RGBA(36, 143, 131, 0.14)
			p.MessageBorder = style.RGBA(74, 194, 178, 0.22)
			p.CodeBg = style.RGBA(11, 14, 24, 0.72)
			p.CodeBorder = style.RGBA(255, 255, 255, 0.09)
			p.TerminalBg = style.RGBA(10, 13, 22, 0.88)
			p.TerminalFg = style.Hex("#DFE5F2")
			p.Shadow = style.RGBA(0, 0, 0, 0.52)
			p.UltraGrad = [3]style.Color{style.Hex("#7583DC"), style.Hex("#D4859D"), style.Hex("#CBB27D")}
			p.FocusGrad = [3]style.Color{style.Hex("#248F83"), style.Hex("#CBB27D"), style.Hex("#7583DC")}
			p.SendGrad = [2]style.Color{style.Hex("#1E8C80"), style.Hex("#34A99B")}
		case "nebula":
			p.Nebula = true
			p.Canvas = style.Hex("#110E24")
			p.Bg2 = style.Hex("#0C1426")
			p.Toolbar = style.RGBA(17, 14, 36, 0.30)
			p.ToolbarBorder = style.RGBA(255, 255, 255, 0.10)
			p.Sidebar = style.RGBA(255, 255, 255, 0.055)
			p.SidebarBorder = style.RGBA(255, 255, 255, 0.10)
			p.SidebarControl = style.RGBA(255, 255, 255, 0.06)
			p.SidebarRowHover = style.RGBA(255, 255, 255, 0.10)
			p.SidebarRowSelected = style.RGBA(255, 255, 255, 0.09)
			p.Surface = style.RGBA(255, 255, 255, 0.06)
			p.SurfaceRaised = style.RGBA(255, 255, 255, 0.09)
			p.PanelOpaque = style.RGB(20, 16, 44) // rgba(20,16,44,1) — opaque floating panel (R-05)
			p.SurfaceHover = style.RGBA(255, 255, 255, 0.10)
			p.SurfacePressed = style.RGBA(255, 255, 255, 0.14)
			p.Border = style.RGBA(255, 255, 255, 0.10)
			p.BorderSubtle = style.RGBA(255, 255, 255, 0.07)
			p.BorderStrong = style.RGBA(255, 255, 255, 0.18)
			p.Text = style.Hex("#E5E1F2")
			p.TextMuted = style.Hex("#BBB3D4")
			p.TextSubtle = style.Hex("#A59CBF")
			p.MultiplierText = p.TextSubtle
			p.IconMuted = style.Hex("#B2A9CB")
			p.Primary = style.Hex("#8B5CF6")
			p.PrimaryFill = style.Hex("#8B5CF6")
			p.PrimaryFg = style.Hex("#FFFFFF")
			p.PrimaryHover = style.Hex("#9B72F8")
			p.PrimaryPressed = style.Hex("#7C3AED")
			p.Accent = style.Hex("#22D3EE")
			p.AccentFill = style.Hex("#22D3EE")
			p.AccentFg = style.Hex("#FFFFFF")
			p.Accent2 = style.Hex("#F472B6")
			p.Accent2Fill = style.Hex("#F472B6")
			p.Warning = style.Hex("#FBBF24")
			p.WarningFill = style.Hex("#FBBF24")
			p.Success = style.Hex("#34D399")
			p.Danger = style.Hex("#FB7185")
			p.Info = style.Hex("#22D3EE")
			p.MessageSurface = style.RGBA(139, 92, 246, 0.28)
			p.MessageBorder = style.RGBA(255, 255, 255, 0.15)
			p.CodeBg = style.RGBA(8, 6, 20, 0.55)
			p.CodeBorder = style.RGBA(255, 255, 255, 0.10)
			p.TerminalBg = style.RGBA(6, 5, 16, 0.78)
			p.TerminalFg = style.Hex("#C9D3EE")
			p.Shadow = style.RGBA(0, 0, 0, 0.65)
		case "graphite":
			p.Nebula = true
			p.Mono = true
			p.Canvas = style.Hex("#1E2026")
			p.Bg2 = style.Hex("#111317")
			p.Toolbar = style.Hex("#1B1D23")
			p.ToolbarBorder = style.RGBA(255, 255, 255, 0.12)
			p.Sidebar = style.Hex("#17191F")
			p.SidebarBorder = style.RGBA(255, 255, 255, 0.11)
			p.SidebarControl = style.RGBA(255, 255, 255, 0.065)
			p.SidebarRowHover = style.RGBA(255, 255, 255, 0.06)
			p.SidebarRowSelected = style.Hex("#282B33")
			p.Surface = style.Hex("#24272F")
			p.SurfaceRaised = style.Hex("#2C2F38")
			p.PanelOpaque = style.Hex("#22252C")
			p.SurfaceHover = style.Hex("#30343E")
			p.SurfacePressed = style.Hex("#353944")
			p.Border = style.RGBA(255, 255, 255, 0.105)
			p.BorderSubtle = style.RGBA(255, 255, 255, 0.062)
			p.BorderStrong = style.RGBA(255, 255, 255, 0.19)
			p.Text = style.Hex("#EFF1F5")
			p.TextMuted = style.Hex("#B6BCC7")
			p.TextSubtle = style.Hex("#A2A8B5")
			p.MultiplierText = p.TextSubtle
			p.IconMuted = style.Hex("#9EA5B2")
			p.Primary = style.Hex("#EFF1F5")
			p.PrimaryFill = style.Hex("#E6E9EF")
			p.PrimaryFg = style.Hex("#16181D")
			p.PrimaryHover = style.Hex("#F7F8FA")
			p.PrimaryPressed = style.Hex("#D4D8E0")
			p.Accent = style.Hex("#D8DCE4")
			p.AccentFill = style.Hex("#BCC2CE")
			p.AccentFg = style.Hex("#15171C")
			p.Accent2 = style.Hex("#A5ACB8")
			p.Accent2Fill = style.Hex("#8B929F")
			p.Warning = style.Hex("#D6B66F")
			p.WarningFill = style.Hex("#C4A255")
			p.Success = style.Hex("#6EC6A2")
			p.Danger = style.Hex("#DB8D89")
			p.Info = style.Hex("#A6B7CC")
			p.MessageSurface = style.Hex("#2A2D36")
			p.MessageBorder = style.RGBA(255, 255, 255, 0.12)
			p.CodeBg = style.Hex("#16181D")
			p.CodeBorder = style.RGBA(255, 255, 255, 0.09)
			p.TerminalBg = style.Hex("#13151A")
			p.TerminalFg = style.Hex("#E7EAEF")
			p.Shadow = style.RGBA(0, 0, 0, 0.50)
			p.UltraGrad = [3]style.Color{style.Hex("#78808F"), style.Hex("#CBB073"), style.Hex("#E5E8EE")}
			p.FocusGrad = [3]style.Color{style.Hex("#7B8290"), style.Hex("#D8DCE4"), style.Hex("#585E6B")}
			p.SendGrad = [2]style.Color{style.Hex("#383C46"), style.Hex("#4F5563")}
		}
	} else {
		p = palette{
			Dark:               false,
			Canvas:             style.Hex("#ffffff"),
			Bg2:                style.Hex("#ffffff"),
			Toolbar:            style.Hex("#ffffff"),
			ToolbarBorder:      style.Hex("#ebebef"),
			Sidebar:            style.Hex("#f8f8fa"),
			SidebarBorder:      style.Hex("#eaeaef"),
			SidebarControl:     style.Hex("#efeff3"),
			SidebarRowHover:    style.Hex("#f1f1f5"),
			SidebarRowSelected: style.Hex("#ffffff"),
			Surface:            style.Hex("#f5f5f7"),
			SurfaceRaised:      style.Hex("#ffffff"),
			PanelOpaque:        style.Hex("#ffffff"),
			SurfaceHover:       style.Hex("#ececf0"),
			SurfacePressed:     style.Hex("#e4e4ea"),
			Border:             style.Hex("#e4e4ea"),
			BorderSubtle:       style.Hex("#efeff3"),
			BorderStrong:       style.Hex("#d0d0d9"),
			Text:               style.Hex("#111114"),
			TextMuted:          style.Hex("#52525c"),
			TextSubtle:         style.Hex("#8a8a96"),
			MultiplierText:     style.Hex("#67618A"),
			IconMuted:          style.Hex("#71717d"),
			Accent:             style.Hex("#4f46e5"),
			AccentFill:         style.Hex("#4f46e5"),
			AccentFg:           style.Hex("#ffffff"),
			Accent2:            style.Hex("#BE185D"),
			Accent2Fill:        style.Hex("#DB2777"),
			Primary:            style.Hex("#18181b"),
			PrimaryFill:        style.Hex("#18181b"),
			PrimaryFg:          style.Hex("#ffffff"),
			PrimaryHover:       style.Hex("#27272c"),
			PrimaryPressed:     style.Hex("#09090b"),
			MessageSurface:     style.Hex("#f5f5f7"),
			MessageBorder:      style.Hex("#e8e8ee"),
			CodeBg:             style.Hex("#f9f9fb"),
			CodeBorder:         style.Hex("#e6e6ec"),
			Success:            style.Hex("#16a34a"),
			Warning:            style.Hex("#d97706"),
			WarningFill:        style.Hex("#F59E0B"),
			Danger:             style.Hex("#dc2626"),
			Info:               style.Hex("#2563eb"),
			TerminalBg:         style.Hex("#f9f9fb"),
			TerminalFg:         style.Hex("#111114"),
			Shadow:             style.RGBA(9, 9, 11, 0.06),
			UltraGrad:          [3]style.Color{style.Hex("#7C3AED"), style.Hex("#DB2777"), style.Hex("#F59E0B")},
			FocusGrad:          [3]style.Color{style.Hex("#7C3AED"), style.Hex("#0891B2"), style.Hex("#DB2777")},
			SendGrad:           [2]style.Color{style.Hex("#7C3AED"), style.Hex("#0891B2")},
		}
		switch preset {
		case "spring-missive":
			p.Nebula = true
			p.Spring = true
			p.Canvas = style.Hex("#FCFBF8")
			p.Bg2 = style.Hex("#F3F1EA")
			p.Toolbar = style.RGBA(248, 246, 240, 0.80)
			p.ToolbarBorder = style.RGBA(214, 208, 194, 0.72)
			p.Sidebar = style.Hex("#F3F1EA")
			p.SidebarBorder = style.RGBA(214, 208, 194, 0.64)
			p.SidebarControl = style.RGBA(252, 251, 247, 0.88)
			p.SidebarRowHover = style.RGBA(255, 255, 255, 0.68)
			p.SidebarRowSelected = style.Hex("#FFFFFF")
			p.Surface = style.Hex("#F7F5EE")
			p.SurfaceRaised = style.Hex("#FFFFFF")
			p.PanelOpaque = style.Hex("#FAF8F2")
			p.SurfaceHover = style.Hex("#EDE9DE")
			p.SurfacePressed = style.Hex("#E4DFD2")
			p.Border = style.Hex("#DFDAD0")
			p.BorderSubtle = style.Hex("#ECE8DE")
			p.BorderStrong = style.Hex("#C9C2B3")
			p.Text = style.Hex("#2B303A")
			p.TextMuted = style.Hex("#4D5666")
			p.TextSubtle = style.Hex("#586273")
			p.MultiplierText = p.TextSubtle
			p.IconMuted = style.Hex("#566071")
			p.Primary = style.Hex("#117A6D")
			p.PrimaryFill = style.Hex("#25A999")
			p.PrimaryFg = style.Hex("#FFFFFF")
			p.PrimaryHover = style.Hex("#1D9788")
			p.PrimaryPressed = style.Hex("#168275")
			p.Accent = style.Hex("#117A6D")
			p.AccentFill = style.Hex("#25A999")
			p.AccentFg = style.Hex("#FFFFFF")
			p.Accent2 = style.Hex("#8B6320")
			p.Accent2Fill = style.Hex("#E2C385")
			p.Warning = style.Hex("#94560A")
			p.WarningFill = style.Hex("#E2C385")
			p.Success = style.Hex("#0F7B5A")
			p.Danger = style.Hex("#BC3658")
			p.Info = style.Hex("#4A59C4")
			p.MessageSurface = style.Hex("#E5FAF5")
			p.MessageBorder = style.RGBA(37, 169, 153, 0.28)
			p.CodeBg = style.Hex("#FFFFFF")
			p.CodeBorder = style.Hex("#E2DED2")
			p.TerminalBg = style.Hex("#FAF8F2")
			p.TerminalFg = style.Hex("#242A35")
			p.Shadow = style.RGBA(36, 42, 53, 0.11)
			p.UltraGrad = [3]style.Color{style.Hex("#6F7EE8"), style.Hex("#E48BA4"), style.Hex("#E2C385")}
			p.FocusGrad = [3]style.Color{style.Hex("#25A999"), style.Hex("#E2C385"), style.Hex("#6F7EE8")}
			p.SendGrad = [2]style.Color{style.Hex("#22A494"), style.Hex("#3CC7B5")}
		case "nebula":
			p.Nebula = true
			p.Canvas = style.Hex("#F4F1FF")
			p.Bg2 = style.Hex("#EEF5FB")
			p.Toolbar = style.RGBA(255, 255, 255, 0.42)
			p.ToolbarBorder = style.RGBA(34, 26, 82, 0.10)
			p.Sidebar = style.RGBA(255, 255, 255, 0.66)
			p.SidebarBorder = style.RGBA(34, 26, 82, 0.10)
			p.SidebarControl = style.RGBA(34, 26, 82, 0.04)
			p.SidebarRowHover = style.RGBA(34, 26, 82, 0.06)
			p.SidebarRowSelected = style.RGBA(255, 255, 255, 0.90)
			p.Surface = style.RGBA(255, 255, 255, 0.72)
			p.SurfaceRaised = style.RGBA(255, 255, 255, 0.90)
			p.PanelOpaque = style.Hex("#F3F2F8") // opaque floating panel (R-05)
			p.SurfaceHover = style.RGBA(34, 26, 82, 0.06)
			p.SurfacePressed = style.RGBA(34, 26, 82, 0.10)
			p.Border = style.RGBA(34, 26, 82, 0.10)
			p.BorderSubtle = style.RGBA(34, 26, 82, 0.06)
			p.BorderStrong = style.RGBA(34, 26, 82, 0.16)
			p.Text = style.Hex("#2A2541")
			p.TextMuted = style.Hex("#504864")
			p.TextSubtle = style.Hex("#5F5675")
			p.MultiplierText = p.TextSubtle
			p.IconMuted = style.Hex("#4F4970")
			p.Primary = style.Hex("#6D28D9")
			p.PrimaryFill = style.Hex("#7C3AED")
			p.PrimaryFg = style.Hex("#FFFFFF")
			p.PrimaryHover = style.Hex("#6D28D9")
			p.PrimaryPressed = style.Hex("#5B21B6")
			p.Accent = style.Hex("#0E7490")
			p.AccentFill = style.Hex("#0891B2")
			p.AccentFg = style.Hex("#FFFFFF")
			p.Accent2 = style.Hex("#BE185D")
			p.Accent2Fill = style.Hex("#DB2777")
			p.Warning = style.Hex("#9A4A06")
			p.WarningFill = style.Hex("#F59E0B")
			p.Success = style.Hex("#047857")
			p.Danger = style.Hex("#BE123C")
			p.Info = style.Hex("#0E7490")
			p.MessageSurface = style.RGBA(124, 58, 237, 0.22)
			p.MessageBorder = style.RGBA(34, 26, 82, 0.11)
			p.CodeBg = style.RGBA(34, 26, 82, 0.05)
			p.CodeBorder = style.RGBA(34, 26, 82, 0.10)
			p.TerminalBg = style.RGBA(250, 249, 255, 0.92)
			p.TerminalFg = style.Hex("#16203B")
			p.Shadow = style.RGBA(60, 44, 130, 0.21)
		case "graphite":
			p.Nebula = true
			p.Mono = true
			p.Canvas = style.Hex("#F6F7F9")
			p.Bg2 = style.Hex("#E4E7EC")
			p.Toolbar = style.Hex("#F3F5F8")
			p.ToolbarBorder = style.RGBA(255, 255, 255, 0.82)
			p.Sidebar = style.Hex("#F0F2F5")
			p.SidebarBorder = style.RGBA(255, 255, 255, 0.78)
			p.SidebarControl = style.RGBA(255, 255, 255, 0.68)
			p.SidebarRowHover = style.RGBA(255, 255, 255, 0.64)
			p.SidebarRowSelected = style.Hex("#FFFFFF")
			p.Surface = style.Hex("#EEF0F4")
			p.SurfaceRaised = style.Hex("#FFFFFF")
			p.PanelOpaque = style.Hex("#F5F6F9")
			p.SurfaceHover = style.Hex("#E6E9EF")
			p.SurfacePressed = style.Hex("#DCE0E8")
			p.Border = style.RGBA(22, 26, 34, 0.095)
			p.BorderSubtle = style.RGBA(22, 26, 34, 0.055)
			p.BorderStrong = style.RGBA(22, 26, 34, 0.165)
			p.Text = style.Hex("#181A1F")
			p.TextMuted = style.Hex("#383D46")
			p.TextSubtle = style.Hex("#474C56")
			p.MultiplierText = p.TextSubtle
			p.IconMuted = style.Hex("#474D57")
			p.Primary = style.Hex("#1B1D22")
			p.PrimaryFill = style.Hex("#23262D")
			p.PrimaryFg = style.Hex("#F5F7FA")
			p.PrimaryHover = style.Hex("#30343D")
			p.PrimaryPressed = style.Hex("#14161A")
			p.Accent = style.Hex("#242830")
			p.AccentFill = style.Hex("#343944")
			p.AccentFg = style.Hex("#FFFFFF")
			p.Accent2 = style.Hex("#484E58")
			p.Accent2Fill = style.Hex("#636A76")
			p.Warning = style.Hex("#6D551F")
			p.WarningFill = style.Hex("#937532")
			p.Success = style.Hex("#225F48")
			p.Danger = style.Hex("#8B3F3C")
			p.Info = style.Hex("#344152")
			p.MessageSurface = style.Hex("#FFFFFF")
			p.MessageBorder = style.RGBA(255, 255, 255, 0.88)
			p.CodeBg = style.Hex("#F3F5F8")
			p.CodeBorder = style.RGBA(22, 26, 34, 0.08)
			p.TerminalBg = style.Hex("#1D1F24")
			p.TerminalFg = style.Hex("#E7EAEF")
			p.Shadow = style.RGBA(18, 24, 34, 0.09)
			p.UltraGrad = [3]style.Color{style.Hex("#4A5362"), style.Hex("#8C743E"), style.Hex("#3B404B")}
			p.FocusGrad = [3]style.Color{style.Hex("#333842"), style.Hex("#78808E"), style.Hex("#23262D")}
			p.SendGrad = [2]style.Color{style.Hex("#202227"), style.Hex("#333740")}
		}
	}

	if !p.Nebula {
		p.PanelOpaque = p.SurfaceRaised
		p.PrimaryFill = p.Primary
		p.AccentFill = p.Accent
	}

	tintMix := float32(0.14)
	if !dark {
		tintMix = 0.10
	}
	p.AccentSurface = p.Canvas.Mix(p.AccentFill, tintMix)
	p.SuccessSurface = p.Canvas.Mix(p.Success, tintMix)
	p.WarningSurface = p.Canvas.Mix(p.WarningFill, tintMix)
	p.DangerSurface = p.Canvas.Mix(p.Danger, tintMix)
	p.InfoSurface = p.Canvas.Mix(p.Info, tintMix)
	p.Focus = p.Accent.Alpha(0.75)
	p.TerminalCursor = p.Accent

	// V1 Breathing Trace (tool-calls-v3 §5.10) state & highlight tokens.
	if p.Mono && !dark {
		p.RunAccent = style.Hex("#3B4554")
		p.OkText = style.Hex("#306A4F")
		p.DiffAdd = style.Hex("#306A4F")
		p.DiffDel = style.Hex("#944743")
		p.FailAccent = style.Hex("#944743")
		p.WaitAccent = style.Hex("#765D24")
		p.HighlightBg = style.RGBA(47, 47, 47, 0.09)
	} else if p.Mono && dark {
		p.RunAccent = style.Hex("#A5B4C8")
		p.OkText = style.Hex("#6FBF9A")
		p.DiffAdd = style.Hex("#6FBF9A")
		p.DiffDel = style.Hex("#D88A86")
		p.FailAccent = style.Hex("#D88A86")
		p.WaitAccent = style.Hex("#D4B46A")
		p.HighlightBg = style.RGBA(255, 255, 255, 0.09)
	} else if p.Spring && !dark {
		p.RunAccent = style.Hex("#117A6D")
		p.OkText = style.Hex("#0F7B5A")
		p.DiffAdd = style.Hex("#0F7B5A")
		p.DiffDel = style.Hex("#BC3658")
		p.FailAccent = style.Hex("#BC3658")
		p.WaitAccent = style.Hex("#94560A")
		p.HighlightBg = style.RGBA(36, 179, 162, 0.11)
	} else if p.Spring && dark {
		p.RunAccent = style.Hex("#4AC2B2")
		p.OkText = style.Hex("#4CC39B")
		p.DiffAdd = style.Hex("#4CC39B")
		p.DiffDel = style.Hex("#DF7690")
		p.FailAccent = style.Hex("#DF7690")
		p.WaitAccent = style.Hex("#DFBA78")
		p.HighlightBg = style.RGBA(74, 194, 178, 0.13)
	} else if dark {
		p.RunAccent = style.Hex("#60A5FA")
		p.OkText = style.Hex("#34D399")
		p.DiffAdd = style.Hex("#34D399")
		p.DiffDel = style.Hex("#FB7185")
		p.FailAccent = style.Hex("#F87171")
		p.WaitAccent = style.Hex("#FBBF24")
		p.HighlightBg = style.RGBA(96, 165, 250, 0.16)
	} else {
		p.RunAccent = style.Hex("#2563EB")
		p.OkText = style.Hex("#047857")
		p.DiffAdd = style.Hex("#047857")
		p.DiffDel = style.Hex("#BE123C")
		p.FailAccent = style.Hex("#BE123C")
		p.WaitAccent = style.Hex("#9A4A06")
		p.HighlightBg = style.RGBA(37, 99, 235, 0.10)
	}

	if prefs.HighContrast {
		p.Border = p.Border.Mix(p.Text, 0.40)
		p.BorderSubtle = p.BorderSubtle.Mix(p.Text, 0.30)
		p.TextMuted = p.TextMuted.Mix(p.Text, 0.35)
		p.TextSubtle = p.TextSubtle.Mix(p.Text, 0.24)
		p.MultiplierText = p.MultiplierText.Mix(p.Text, 0.24)
		p.Focus = p.Text
	}
	p.GlassLevel = float32(defaultGlassTransparency) / 100.0
	p.WallpaperFit = ui.Cover
	p.WallpaperBlur = float32(defaultWallpaperBlur) / 100.0
	p.UIFont = defaultUIFont
	p.CodeFont = defaultCodeFont
	p.ChatFontSize = defaultChatFontSize
	p.ReduceMotion = prefs.ReduceMotion
	return p
}

func (p palette) editorTheme(native *ui.Theme) *editor.Theme {
	ct := editor.DefaultTheme(native)
	ct.Background = p.CodeBg
	ct.Text = p.Text
	ct.LineNumber = p.TextSubtle
	ct.ActiveLineNumber = p.Text
	ct.Cursor = p.Accent
	ct.Selection = p.Accent.Alpha(0.24)
	ct.InactiveSelection = p.Accent.Alpha(0.14)
	ct.IndentGuide = p.BorderSubtle
	ct.WrapGuide = p.Border
	if p.Nebula {
		ct.Added = p.Success
		ct.Deleted = p.Danger
		ct.Modified = p.Accent
	} else if p.Dark {
		ct.Added = style.Hex("#34d399")
		ct.Deleted = style.Hex("#f87171")
		ct.Modified = p.Accent
	} else {
		ct.Added = style.Hex("#16a34a")
		ct.Deleted = style.Hex("#dc2626")
		ct.Modified = p.Accent
	}
	return ct
}

type projectColorSwatch struct {
	Key     string
	LightBg string
	LightFg string
	DarkBg  string
	DarkFg  string
}

var (
	projectRose    = projectColorSwatch{Key: "rose", LightBg: "#F4DDE1", LightFg: "#9B354B", DarkBg: "#3E2A34", DarkFg: "#E2A7B4"}
	projectBlue    = projectColorSwatch{Key: "blue", LightBg: "#E3EBF9", LightFg: "#375D97", DarkBg: "#28364C", DarkFg: "#A6BCE4"}
	projectEmerald = projectColorSwatch{Key: "emerald", LightBg: "#DFF0E5", LightFg: "#326C4D", DarkBg: "#273A32", DarkFg: "#98CBAE"}
	projectViolet  = projectColorSwatch{Key: "violet", LightBg: "#EDE6F6", LightFg: "#6E4D96", DarkBg: "#362D47", DarkFg: "#C3B0DF"}
	projectOrange  = projectColorSwatch{Key: "orange", LightBg: "#F6E7DA", LightFg: "#984A2D", DarkBg: "#3E3028", DarkFg: "#E0AD8F"}
	projectCyan    = projectColorSwatch{Key: "cyan", LightBg: "#DFEDF4", LightFg: "#35647C", DarkBg: "#283A47", DarkFg: "#98C8DB"}
	projectPink    = projectColorSwatch{LightBg: "#F4E3ED", LightFg: "#8E416B", DarkBg: "#402C3A", DarkFg: "#DBA9C4"}
	projectAmber   = projectColorSwatch{Key: "amber", LightBg: "#F6EDD0", LightFg: "#795417", DarkBg: "#3A3325", DarkFg: "#DCC486"}
	projectTeal    = projectColorSwatch{Key: "teal", LightBg: "#DDEFEA", LightFg: "#2B685D", DarkBg: "#293C3A", DarkFg: "#97C9BD"}

	projectColorSwatches = []projectColorSwatch{
		projectRose, projectBlue, projectEmerald, projectViolet, projectOrange, projectCyan, projectAmber, projectTeal,
	}
	// Keep the name-to-color mapping for projects with automatic colors.
	projectMonogramSwatches = [...]projectColorSwatch{
		projectBlue, projectEmerald, projectViolet, projectOrange, projectCyan, projectPink, projectAmber, projectTeal,
	}
)

func (sw projectColorSwatch) colors(dark bool) (bg, fg style.Color) {
	if dark {
		return style.Hex(sw.DarkBg), style.Hex(sw.DarkFg)
	}
	return style.Hex(sw.LightBg), style.Hex(sw.LightFg)
}

func projectSwatchColors(colorKey, fallbackName string, dark bool) (bg, fg, border style.Color) {
	key := strings.ToLower(strings.TrimSpace(colorKey))
	if key != "" {
		for _, sw := range projectColorSwatches {
			if sw.Key == key {
				bg, fg = sw.colors(dark)
				return bg, fg, fg.Alpha(0.16)
			}
		}
	}
	return monogramStyle(fallbackName, dark)
}

func monogramStyle(name string, dark bool) (bg, fg, border style.Color) {
	h := fnv.New32a()
	_, _ = h.Write([]byte(strings.ToLower(strings.TrimSpace(name))))
	sw := projectMonogramSwatches[h.Sum32()%uint32(len(projectMonogramSwatches))]
	bg, fg = sw.colors(dark)
	border = fg.Alpha(0.14)
	return bg, fg, border
}

func monogramLetters(name string) string {
	clean := strings.TrimSpace(name)
	if clean == "" {
		return "P"
	}
	parts := strings.FieldsFunc(clean, func(r rune) bool {
		return r == '-' || r == '_' || r == ' ' || r == '.' || r == '/'
	})
	if len(parts) >= 2 {
		a := []rune(parts[0])
		b := []rune(parts[1])
		if len(a) > 0 && len(b) > 0 {
			return strings.ToUpper(string([]rune{a[0], b[0]}))
		}
	}
	runes := []rune(clean)
	if len(runes) >= 2 && runes[0] < 128 && runes[1] < 128 {
		return strings.ToUpper(string(runes[:2]))
	}
	for _, r := range runes {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			return strings.ToUpper(string(r))
		}
	}
	return strings.ToUpper(string(runes[0]))
}

// drawNebulaBackdrop paints the C Nebula Glass window canvas once behind the shell:
// a 135° linear gradient overlaid with the three soft radial nebula glows (purple, cyan, rose).
func drawNebulaBackdrop(pt *ui.Painter, r ui.Rect, dark bool) {
	drawNebulaBackdropRounded(pt, r, dark, 0)
}

// drawNebulaBackdropRounded paints the Nebula Glass atmospheric canvas clipped to
// a rounded rectangle of the given corner radius (used by floating modal sheets).
func drawNebulaBackdropRounded(pt *ui.Painter, r ui.Rect, dark bool, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if dark {
		pt.FillGradient(r, ui.LinearGradient{
			From:  style.Hex("#120E2A"),
			To:    style.Hex("#0B1528"),
			Angle: 135,
		}, radius)
		// Top-left violet glow (#6D28D9 @ 33%)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.0},
			Radius: max(r.W*0.48, 420),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#6D28D9").Alpha(0.33), At: 0},
				{Color: style.Hex("#6D28D9").Alpha(0), At: 0.62},
			},
		}, radius)
		// Bottom-right cyan glow (#0891B2 @ 33%)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 1.0, Y: 1.0},
			Radius: max(r.W*0.52, 460),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#0891B2").Alpha(0.33), At: 0},
				{Color: style.Hex("#0891B2").Alpha(0), At: 0.62},
			},
		}, radius)
		// Upper-center-right magenta glow (#DB2777 @ 20%)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.62, Y: 0.30},
			Radius: max(r.W*0.36, 340),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#DB2777").Alpha(0.20), At: 0},
				{Color: style.Hex("#DB2777").Alpha(0), At: 0.65},
			},
		}, radius)
		return
	}
	// Light v11-light soft nebula mist
	pt.FillGradient(r, ui.LinearGradient{
		From:  style.Hex("#F7F4FF"),
		To:    style.Hex("#EEF5FB"),
		Angle: 135,
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.08, Y: 0.0},
		Radius: max(r.W*0.48, 420),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#C4B5FD").Alpha(0.45), At: 0},
			{Color: style.Hex("#C4B5FD").Alpha(0), At: 0.62},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 1.0, Y: 1.0},
		Radius: max(r.W*0.52, 460),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#A5F3FC").Alpha(0.45), At: 0},
			{Color: style.Hex("#A5F3FC").Alpha(0), At: 0.62},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.62, Y: 0.30},
		Radius: max(r.W*0.36, 340),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#FBCFE8").Alpha(0.35), At: 0},
			{Color: style.Hex("#FBCFE8").Alpha(0), At: 0.65},
		},
	}, radius)
}

// atelierChrome centralizes all material tokens for the unified Atelier Workbench Shell
// so every color preset (Spring, Nebula Glass, Cobalt, Astral, Ocean, Grove, Ember, Iris)
// shares one layout architecture with zero hardcoded per-theme branches in shell widgets.
type atelierChrome struct {
	TopbarBg      style.Color
	TopbarBorder  style.Color
	SidebarBg     style.Color
	SidebarBorder style.Color
	SidebarShadow style.Color
	IslandBorder  style.Color
	IslandShadow  style.Color
	RightIslandBg style.Color
	RightIslandBd style.Color
	RightIslandSh style.Color
	RailActiveBg  style.Color
	RailActiveBd  style.Color
	RailActiveFg  style.Color
	BrandChipBg   style.Color
	BrandChipBd   style.Color
	BrandChipFg   style.Color
	RibbonGrad    [3]style.Color
}

func resolveAtelierChrome(p palette) atelierChrome {
	if p.Mono {
		if p.Dark {
			return atelierChrome{
				TopbarBg:      p.Toolbar,
				TopbarBorder:  style.RGBA(255, 255, 255, 0.13),
				SidebarBg:     p.Sidebar,
				SidebarBorder: style.RGBA(255, 255, 255, 0.12),
				SidebarShadow: style.RGBA(0, 0, 0, 0.40),
				IslandBorder:  style.RGBA(255, 255, 255, 0.12),
				IslandShadow:  style.RGBA(0, 0, 0, 0.42),
				RightIslandBg: p.Canvas,
				RightIslandBd: style.RGBA(255, 255, 255, 0.12),
				RightIslandSh: style.RGBA(0, 0, 0, 0.40),
				RailActiveBg:  style.RGBA(255, 255, 255, 0.13),
				RailActiveBd:  style.RGBA(255, 255, 255, 0.22),
				RailActiveFg:  p.Text,
				BrandChipBg:   style.RGBA(255, 255, 255, 0.08),
				BrandChipBd:   style.RGBA(255, 255, 255, 0.14),
				BrandChipFg:   p.Text,
				RibbonGrad:    [3]style.Color{style.Hex("#8F96A4"), style.Hex("#D4D8E0"), style.Hex("#7B8290")},
			}
		}
		return atelierChrome{
			TopbarBg:      p.Toolbar,
			TopbarBorder:  style.RGBA(255, 255, 255, 0.66),
			SidebarBg:     p.Sidebar,
			SidebarBorder: style.RGBA(255, 255, 255, 0.62),
			SidebarShadow: style.RGBA(18, 24, 34, 0.085),
			IslandBorder:  style.RGBA(255, 255, 255, 0.68),
			IslandShadow:  style.RGBA(18, 24, 34, 0.09),
			RightIslandBg: p.Canvas,
			RightIslandBd: style.RGBA(255, 255, 255, 0.66),
			RightIslandSh: style.RGBA(18, 24, 34, 0.085),
			RailActiveBg:  style.RGBA(255, 255, 255, 0.72),
			RailActiveBd:  style.RGBA(255, 255, 255, 0.90),
			RailActiveFg:  p.Text,
			BrandChipBg:   style.RGBA(255, 255, 255, 0.45),
			BrandChipBd:   style.RGBA(255, 255, 255, 0.72),
			BrandChipFg:   p.Text,
			RibbonGrad:    [3]style.Color{style.Hex("#282C34"), style.Hex("#5B6270"), style.Hex("#363B46")},
		}
	}
	if p.Spring {
		if p.Dark {
			return atelierChrome{
				TopbarBg:      p.Toolbar,
				TopbarBorder:  style.RGBA(255, 255, 255, 0.13),
				SidebarBg:     style.RGBA(20, 26, 44, 0.80),
				SidebarBorder: style.RGBA(255, 255, 255, 0.12),
				SidebarShadow: style.RGBA(0, 0, 0, 0.42),
				IslandBorder:  style.RGBA(255, 255, 255, 0.12),
				IslandShadow:  style.RGBA(0, 0, 0, 0.44),
				RightIslandBg: style.Hex("#161C2E"),
				RightIslandBd: style.RGBA(255, 255, 255, 0.12),
				RightIslandSh: style.RGBA(0, 0, 0, 0.42),
				RailActiveBg:  style.RGBA(36, 143, 131, 0.18),
				RailActiveBd:  p.AccentFill.Alpha(0.34),
				RailActiveFg:  p.Accent,
				BrandChipBg:   style.RGBA(203, 178, 125, 0.14),
				BrandChipBd:   style.RGBA(203, 178, 125, 0.26),
				BrandChipFg:   style.Hex("#CBB27D"),
				RibbonGrad:    [3]style.Color{style.Hex("#248F83").Alpha(0.84), style.Hex("#4AC2B2").Alpha(0.76), style.Hex("#CBB27D").Alpha(0.70)},
			}
		}
		return atelierChrome{
			TopbarBg:      style.Hex("#F6F4EC"),
			TopbarBorder:  style.RGBA(255, 255, 255, 0.72),
			SidebarBg:     style.Hex("#F3F1E8"),
			SidebarBorder: style.RGBA(255, 255, 255, 0.68),
			SidebarShadow: style.RGBA(36, 42, 53, 0.08),
			IslandBorder:  style.RGBA(255, 255, 255, 0.74),
			IslandShadow:  style.RGBA(36, 42, 53, 0.085),
			RightIslandBg: style.Hex("#FBF9F4"),
			RightIslandBd: style.RGBA(255, 255, 255, 0.72),
			RightIslandSh: style.RGBA(36, 42, 53, 0.08),
			RailActiveBg:  style.RGBA(255, 255, 255, 0.78),
			RailActiveBd:  style.RGBA(255, 255, 255, 0.92),
			RailActiveFg:  p.Primary,
			BrandChipBg:   style.Hex("#F5E8CA"),
			BrandChipBd:   style.Hex("#D8B874").Alpha(0.65),
			BrandChipFg:   style.Hex("#6B501E"),
			RibbonGrad:    [3]style.Color{style.Hex("#22A494"), style.Hex("#58DFCA"), style.Hex("#E2C385")},
		}
	}

	if p.Nebula {
		if p.Dark {
			return atelierChrome{
				TopbarBg:      style.Hex("#161230"),
				TopbarBorder:  style.RGBA(255, 255, 255, 0.13),
				SidebarBg:     style.Hex("#15112E"),
				SidebarBorder: style.RGBA(255, 255, 255, 0.12),
				SidebarShadow: style.RGBA(0, 0, 0, 0.44),
				IslandBorder:  style.RGBA(255, 255, 255, 0.12),
				IslandShadow:  style.RGBA(0, 0, 0, 0.46),
				RightIslandBg: style.Hex("#181434"),
				RightIslandBd: style.RGBA(255, 255, 255, 0.12),
				RightIslandSh: style.RGBA(0, 0, 0, 0.44),
				RailActiveBg:  style.RGBA(139, 92, 246, 0.22),
				RailActiveBd:  p.PrimaryFill.Alpha(0.42),
				RailActiveFg:  style.Hex("#DDD6FE"),
				BrandChipBg:   style.RGBA(139, 92, 246, 0.22),
				BrandChipBd:   style.RGBA(167, 139, 250, 0.36),
				BrandChipFg:   style.Hex("#DDD6FE"),
				RibbonGrad:    [3]style.Color{style.Hex("#8B5CF6"), style.Hex("#38BDF8"), style.Hex("#22D3EE")},
			}
		}
		return atelierChrome{
			TopbarBg:      style.Hex("#F3F0FC"),
			TopbarBorder:  style.RGBA(255, 255, 255, 0.72),
			SidebarBg:     style.Hex("#F1EEFB"),
			SidebarBorder: style.RGBA(255, 255, 255, 0.68),
			SidebarShadow: style.RGBA(68, 44, 152, 0.085),
			IslandBorder:  style.RGBA(255, 255, 255, 0.74),
			IslandShadow:  style.RGBA(68, 44, 152, 0.09),
			RightIslandBg: style.Hex("#F7F5FD"),
			RightIslandBd: style.RGBA(255, 255, 255, 0.72),
			RightIslandSh: style.RGBA(68, 44, 152, 0.085),
			RailActiveBg:  style.RGBA(255, 255, 255, 0.78),
			RailActiveBd:  style.RGBA(255, 255, 255, 0.92),
			RailActiveFg:  p.Primary,
			BrandChipBg:   style.RGBA(124, 58, 237, 0.12),
			BrandChipBd:   style.RGBA(124, 58, 237, 0.26),
			BrandChipFg:   p.Primary,
			RibbonGrad:    [3]style.Color{style.Hex("#7C3AED"), style.Hex("#3B82F6"), style.Hex("#0891B2")},
		}
	}

	// All other color presets (Cobalt, Astral, Ocean, Grove, Ember, Iris)
	if p.Dark {
		return atelierChrome{
			TopbarBg:      p.Toolbar,
			TopbarBorder:  p.ToolbarBorder,
			SidebarBg:     p.Surface,
			SidebarBorder: p.Border,
			SidebarShadow: style.RGBA(0, 0, 0, 0.36),
			IslandBorder:  p.Border,
			IslandShadow:  style.RGBA(0, 0, 0, 0.38),
			RightIslandBg: p.SurfaceRaised,
			RightIslandBd: p.Border,
			RightIslandSh: style.RGBA(0, 0, 0, 0.36),
			RailActiveBg:  p.AccentFill.Alpha(0.18),
			RailActiveBd:  p.AccentFill.Alpha(0.36),
			RailActiveFg:  p.Accent,
			BrandChipBg:   p.AccentFill.Alpha(0.18),
			BrandChipBd:   p.AccentFill.Alpha(0.34),
			BrandChipFg:   p.Accent,
			RibbonGrad:    [3]style.Color{p.SendGrad[0], p.Accent, p.SendGrad[1]},
		}
	}
	return atelierChrome{
		TopbarBg:      p.Canvas.Mix(p.Sidebar, 0.35),
		TopbarBorder:  p.ToolbarBorder,
		SidebarBg:     p.SurfaceRaised.Alpha(0.94),
		SidebarBorder: p.Border,
		SidebarShadow: style.RGBA(15, 23, 42, 0.055),
		IslandBorder:  p.Border,
		IslandShadow:  style.RGBA(15, 23, 42, 0.055),
		RightIslandBg: p.SurfaceRaised,
		RightIslandBd: p.Border,
		RightIslandSh: style.RGBA(15, 23, 42, 0.06),
		RailActiveBg:  style.Hex("#FFFFFF"),
		RailActiveBd:  p.AccentFill.Alpha(0.30),
		RailActiveFg:  p.Accent,
		BrandChipBg:   p.AccentSurface,
		BrandChipBd:   p.AccentFill.Alpha(0.28),
		BrandChipFg:   p.Accent,
		RibbonGrad:    [3]style.Color{p.SendGrad[0], p.Accent, p.SendGrad[1]},
	}
}

// Leave the gradient in its original coordinate system. Beyond its final
// transparent stop no pixel can change, even when the underlying glass moves.
func fillAmbientGradient(pt *ui.Painter, r ui.Rect, g ui.RadialGradient, corner float32) {
	if len(g.Stops) > 0 && g.Radius > 0 && r.W*r.H >= 256*256 {
		last := g.Stops[len(g.Stops)-1]
		if last.Color.A == 0 && last.At > 0 {
			center := g.Center
			if center == (ui.Point{}) {
				center = ui.Point{X: 0.5, Y: 0.5}
			}
			// The painter snaps its gradient rectangle to device pixels.
			reach := g.Radius*last.At + 2/max(pt.Scale(), 0.01)
			cx, cy := r.X+r.W*center.X, r.Y+r.H*center.Y
			clip := ui.Rect{X: cx - reach, Y: cy - reach, W: 2 * reach, H: 2 * reach}
			w := min(r.X+r.W, cx+reach) - max(r.X, cx-reach)
			h := min(r.Y+r.H, cy+reach) - max(r.Y, cy-reach)
			if w*h < r.W*r.H*0.75 {
				pt.Clip(clip, 0, func() { pt.FillRadialGradient(r, g, corner) })
				return
			}
		}
	}
	pt.FillRadialGradient(r, g, corner)
}

// drawThemeBackdropRounded dispatches the atmospheric L0 workbench/modal backdrop for
// EVERY theme preset (Spring Missive, Nebula Glass, and all tonal coding presets).
// When a custom or preset wallpaper is active, the wallpaper is composited behind a
// clarity-scaled frosted veil while strictly preserving EVERY theme's signature linear
// and radial gradients on top.
func drawThemeBackdropRounded(pt *ui.Painter, r ui.Rect, p palette, radius float32) {
	if p.Mono {
		drawMonoBackdropWithPalette(pt, r, p, radius)
		return
	}
	if p.Spring {
		drawSpringBackdropWithPalette(pt, r, p, radius)
		return
	}
	if p.Nebula {
		drawNebulaBackdropWithPalette(pt, r, p, radius)
		return
	}
	drawPresetBackdropRounded(pt, r, p, radius)
}

func drawMonoBackdropWithPalette(pt *ui.Painter, r ui.Rect, p palette, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	from, to := style.Hex("#E9ECF0"), style.Hex("#DFE3EA")
	if p.Dark {
		from, to = style.Hex("#16181D"), style.Hex("#0D0F13")
	}
	pt.FillGradient(r, ui.LinearGradient{From: from, To: to, Angle: 138}, radius)
	if p.hasWallpaper() && !pt.Preferences().ReduceTransparency && !glassIsSolid(p.GlassLevel) {
		drawWallpaperLayer(pt, r, p, radius)
		washA := wallpaperThemeWashAlpha(p.Dark, p.GlassLevel)
		pt.FillGradient(r, ui.LinearGradient{
			From:  from.Alpha(washA),
			To:    to.Alpha(washA),
			Angle: 138,
		}, radius)
	}
	// Studio directional lighting over brushed anodized aluminum/obsidian so translucent
	// Liquid Glass panes pick up cohesive luminous depth without any chromatic distraction.
	if p.Dark {
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.10, Y: 0.03},
			Radius: max(r.W*0.52, 440),
			Stops: []ui.GradientStop{
				{Color: style.RGBA(255, 255, 255, 0.055), At: 0},
				{Color: style.RGBA(255, 255, 255, 0), At: 0.72},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.90, Y: 0.92},
			Radius: max(r.W*0.48, 400),
			Stops: []ui.GradientStop{
				{Color: style.RGBA(176, 194, 210, 0.038), At: 0},
				{Color: style.RGBA(176, 194, 210, 0), At: 0.72},
			},
		}, radius)
		return
	}
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.10, Y: 0.03},
		Radius: max(r.W*0.56, 480),
		Stops: []ui.GradientStop{
			{Color: style.RGBA(255, 255, 255, 0.52), At: 0},
			{Color: style.RGBA(255, 255, 255, 0), At: 0.74},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.88, Y: 0.90},
		Radius: max(r.W*0.50, 420),
		Stops: []ui.GradientStop{
			{Color: style.RGBA(232, 238, 245, 0.36), At: 0},
			{Color: style.RGBA(232, 238, 245, 0), At: 0.72},
		},
	}, radius)
}

func drawNebulaBackdropWithPalette(pt *ui.Painter, r ui.Rect, p palette, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if !p.hasWallpaper() || pt.Preferences().ReduceTransparency || glassIsSolid(p.GlassLevel) {
		drawNebulaBackdropRounded(pt, r, p.Dark, radius)
		return
	}
	from, to := style.Hex("#F7F4FF"), style.Hex("#EEF5FB")
	if p.Dark {
		from, to = style.Hex("#120E2A"), style.Hex("#0B1528")
	}
	// 1. Solid theme gradient underlay (clean fallback for transparent PNG/SVG or Contain fit).
	pt.FillGradient(r, ui.LinearGradient{From: from, To: to, Angle: 135}, radius)
	// 2. Clipped wallpaper image + L0 frosted backdrop Gaussian blur.
	drawWallpaperLayer(pt, r, p, radius)
	// 3. Preserved theme diagonal linear gradient wash (driven solely by global GlassLevel).
	washA := wallpaperThemeWashAlpha(p.Dark, p.GlassLevel)
	pt.FillGradient(r, ui.LinearGradient{
		From:  from.Alpha(washA),
		To:    to.Alpha(washA),
		Angle: 135,
	}, radius)
	// 4. Preserved Nebula Glass triple radial aurora glows on top.
	if p.Dark {
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.0},
			Radius: max(r.W*0.48, 420),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#6D28D9").Alpha(0.35), At: 0},
				{Color: style.Hex("#6D28D9").Alpha(0), At: 0.62},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 1.0, Y: 1.0},
			Radius: max(r.W*0.52, 460),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#0891B2").Alpha(0.35), At: 0},
				{Color: style.Hex("#0891B2").Alpha(0), At: 0.62},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.62, Y: 0.30},
			Radius: max(r.W*0.36, 340),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#DB2777").Alpha(0.22), At: 0},
				{Color: style.Hex("#DB2777").Alpha(0), At: 0.65},
			},
		}, radius)
		return
	}
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.08, Y: 0.0},
		Radius: max(r.W*0.48, 420),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#C4B5FD").Alpha(0.45), At: 0},
			{Color: style.Hex("#C4B5FD").Alpha(0), At: 0.62},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 1.0, Y: 1.0},
		Radius: max(r.W*0.52, 460),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#A5F3FC").Alpha(0.45), At: 0},
			{Color: style.Hex("#A5F3FC").Alpha(0), At: 0.62},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.62, Y: 0.30},
		Radius: max(r.W*0.36, 340),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#FBCFE8").Alpha(0.35), At: 0},
			{Color: style.Hex("#FBCFE8").Alpha(0), At: 0.65},
		},
	}, radius)
}

func drawSpringBackdropWithPalette(pt *ui.Painter, r ui.Rect, p palette, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if !p.hasWallpaper() || pt.Preferences().ReduceTransparency || glassIsSolid(p.GlassLevel) {
		drawSpringBackdropRoundedScaled(pt, r, p.Dark, radius, p.wallpaperBlurScale)
		return
	}
	from, to := style.Hex("#F5F3EC"), style.Hex("#EFECE4")
	if p.Dark {
		from, to = style.Hex("#111525"), style.Hex("#171E35")
	}
	// 1. Solid theme gradient underlay.
	pt.FillGradient(r, ui.LinearGradient{From: from, To: to, Angle: 145}, radius)
	// 2. Clipped wallpaper image + L0 frosted backdrop Gaussian blur.
	drawWallpaperLayer(pt, r, p, radius)
	// 3. Preserved FireFly diagonal linear gradient wash (driven solely by global GlassLevel).
	washA := wallpaperThemeWashAlpha(p.Dark, p.GlassLevel)
	pt.FillGradient(r, ui.LinearGradient{
		From:  from.Alpha(washA),
		To:    to.Alpha(washA),
		Angle: 145,
	}, radius)
	// 4. Preserved FireFly multi-corner radial glows (and light plaid weave).
	if p.Dark {
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.02},
			Radius: max(r.W*0.48, 420),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#248F83").Alpha(0.18), At: 0},
				{Color: style.Hex("#248F83").Alpha(0), At: 0.70},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.58, Y: 1.02},
			Radius: max(r.W*0.56, 480),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#6674D4").Alpha(0.19), At: 0},
				{Color: style.Hex("#D17D96").Alpha(0.11), At: 0.44},
				{Color: style.Hex("#6674D4").Alpha(0), At: 0.76},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.92, Y: 0.06},
			Radius: max(r.W*0.34, 320),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#CBB27D").Alpha(0.11), At: 0},
				{Color: style.Hex("#CBB27D").Alpha(0), At: 0.68},
			},
		}, radius)
		return
	}
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.10, Y: 0.02},
		Radius: max(r.W*0.50, 460),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#52DEC9").Alpha(0.20), At: 0},
			{Color: style.Hex("#52DEC9").Alpha(0), At: 0.76},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.84, Y: 0.06},
		Radius: max(r.W*0.40, 380),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#E5C787").Alpha(0.15), At: 0},
			{Color: style.Hex("#E5C787").Alpha(0), At: 0.72},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.90, Y: 0.96},
		Radius: max(r.W*0.56, 520),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#7484EC").Alpha(0.18), At: 0},
			{Color: style.Hex("#E78FA8").Alpha(0.12), At: 0.44},
			{Color: style.Hex("#7484EC").Alpha(0), At: 0.78},
		},
	}, radius)
	if radius == 0 {
		const step = float32(32)
		lineCol := style.Hex("#B8904C").Alpha(0.038)
		for x := r.X + step; x < r.X+r.W; x += step {
			pt.Fill(ui.Rect{X: x, Y: r.Y, W: 1, H: r.H}, lineCol, 0)
		}
		for y := r.Y + step; y < r.Y+r.H; y += step {
			pt.Fill(ui.Rect{X: r.X, Y: y, W: r.W, H: 1}, lineCol, 0)
		}
	}
}

// drawPresetBackdropRounded paints a refined tonal L0 workbench tray for non-Spring /
// non-Nebula color presets so floating sidebar and stage islands sit cleanly with depth.
func drawPresetBackdropRounded(pt *ui.Painter, r ui.Rect, p palette, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	from := p.Sidebar
	to := p.Sidebar.Mix(p.Canvas, 0.28)
	if !p.Dark {
		from = p.Sidebar.Mix(p.Border, 0.22)
		to = p.Sidebar
	}
	pt.FillGradient(r, ui.LinearGradient{
		From:  from,
		To:    to,
		Angle: 145,
	}, radius)
	if drawWallpaperLayer(pt, r, p, radius) {
		washA := wallpaperThemeWashAlpha(p.Dark, p.GlassLevel)
		pt.FillGradient(r, ui.LinearGradient{
			From:  from.Alpha(washA),
			To:    to.Alpha(washA),
			Angle: 145,
		}, radius)
	}
	glowAlpha := float32(0.06)
	if p.Dark {
		glowAlpha = 0.09
	}
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.08, Y: 0.02},
		Radius: max(r.W*0.44, 380),
		Stops: []ui.GradientStop{
			{Color: p.SendGrad[0].Alpha(glowAlpha), At: 0},
			{Color: p.SendGrad[0].Alpha(0), At: 0.72},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.94, Y: 0.96},
		Radius: max(r.W*0.46, 400),
		Stops: []ui.GradientStop{
			{Color: p.SendGrad[1].Alpha(glowAlpha * 0.85), At: 0},
			{Color: p.SendGrad[1].Alpha(0), At: 0.72},
		},
	}, radius)
}

// drawAtelierIslandBg paints the elevated L1 main stage island surface for every theme preset.
func drawAtelierIslandBg(pt *ui.Painter, r ui.Rect, p palette, radius float32) {
	drawAtelierIslandBgWithBypass(pt, r, p, radius, false)
}

// drawAtelierIslandBgWithBypass paints the L1 main stage island surface. When a wallpaper is
// active (and frosted glass is enabled), it transforms into a clarity-responsive frosted glass
// pane that reveals the wallpaper underneath while strictly preserving EVERY theme's corner
// radial gradients and adding delicate optical glass catchlights.
func drawAtelierIslandBgWithBypass(pt *ui.Painter, r ui.Rect, p palette, radius float32, bypass bool) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if p.hasWallpaper() && !pt.Preferences().ReduceTransparency && !glassIsSolid(p.GlassLevel) {
		_ = bypass
		radii := [4]float32{radius, radius, radius, radius}
		// Wallpaper Gaussian diffusion is pre-folded into workbench-backdrop.Cache()
		// (see wallpaperCachedBackdropBlur). Avoiding a second live backdrop blur here
		// eliminates 60–120M texture taps/frame and preserves GPU partial redraw while
		// scrolling or animating active-run spinners inside atelier-main-island.
		tintA := wallpaperIslandTintAlpha(p, p.GlassLevel)
		if p.Mono {
			pt.Fill(r, p.Canvas.Alpha(tintA), radius)
		} else if p.Spring {
			if p.Dark {
				pt.Fill(r, style.Hex("#171E32").Alpha(tintA), radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.94, Y: 0.94},
					Radius: max(r.W*0.44, 360),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#6F7EE8").Alpha(0.15), At: 0},
						{Color: style.Hex("#E48BA4").Alpha(0.09), At: 0.45},
						{Color: style.Hex("#6F7EE8").Alpha(0), At: 0.74},
					},
				}, radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.08, Y: 0.04},
					Radius: max(r.W*0.38, 300),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#29B2A1").Alpha(0.13), At: 0},
						{Color: style.Hex("#29B2A1").Alpha(0), At: 0.68},
					},
				}, radius)
			} else {
				pt.Fill(r, style.Hex("#FCFBF8").Alpha(tintA), radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.94, Y: 0.94},
					Radius: max(r.W*0.48, 420),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#7484EC").Alpha(0.12), At: 0},
						{Color: style.Hex("#E78FA8").Alpha(0.075), At: 0.44},
						{Color: style.Hex("#7484EC").Alpha(0), At: 0.74},
					},
				}, radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.08, Y: 0.04},
					Radius: max(r.W*0.42, 340),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#52DEC9").Alpha(0.11), At: 0},
						{Color: style.Hex("#52DEC9").Alpha(0), At: 0.70},
					},
				}, radius)
			}
		} else if p.Nebula {
			if p.Dark {
				pt.Fill(r, style.RGB(18, 15, 40).Alpha(tintA), radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.92, Y: 0.92},
					Radius: max(r.W*0.44, 360),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#0891B2").Alpha(0.12), At: 0},
						{Color: style.Hex("#0891B2").Alpha(0), At: 0.72},
					},
				}, radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.08, Y: 0.04},
					Radius: max(r.W*0.38, 300),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#6D28D9").Alpha(0.11), At: 0},
						{Color: style.Hex("#6D28D9").Alpha(0), At: 0.70},
					},
				}, radius)
			} else {
				pt.Fill(r, style.RGB(255, 255, 255).Alpha(tintA), radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.94, Y: 0.94},
					Radius: max(r.W*0.44, 380),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#A5F3FC").Alpha(0.16), At: 0},
						{Color: style.Hex("#A5F3FC").Alpha(0), At: 0.72},
					},
				}, radius)
				fillAmbientGradient(pt, r, ui.RadialGradient{
					Center: ui.Point{X: 0.08, Y: 0.04},
					Radius: max(r.W*0.38, 320),
					Stops: []ui.GradientStop{
						{Color: style.Hex("#C4B5FD").Alpha(0.14), At: 0},
						{Color: style.Hex("#C4B5FD").Alpha(0), At: 0.70},
					},
				}, radius)
			}
		} else {
			base := p.Canvas
			if p.Dark {
				base = p.Canvas.Mix(p.Surface, 0.55)
			}
			pt.Fill(r, base.Alpha(tintA), radius)
		}
		sheen, spec := frostedGlassSheen(p.Dark, false)
		paintGlassOpticalSheen(pt, r, radii, scaleGlassSheen(sheen.Alpha(0.65), p.GlassLevel), scaleGlassSheen(spec.Alpha(0.75), p.GlassLevel))
		return
	}
	if p.Mono {
		if glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
			pt.Fill(r, p.Canvas, radius)
			return
		}
		tintA := float32(0.76)
		if p.Dark {
			tintA = 0.80
		}
		tintA = scaleGlassTint(tintA, p.GlassLevel)
		pt.Fill(r, p.Canvas.Alpha(tintA), radius)
		// Subtle internal studio frost reflection + crisp top-left glass bevel so the main
		// stage island shares one single translucent quartz-glass material with sidebar & topbar.
		if p.Dark {
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.08, Y: 0.04},
				Radius: max(r.W*0.48, 360),
				Stops: []ui.GradientStop{
					{Color: style.RGBA(255, 255, 255, 0.032), At: 0},
					{Color: style.RGBA(255, 255, 255, 0), At: 0.74},
				},
			}, radius)
		} else {
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.08, Y: 0.04},
				Radius: max(r.W*0.52, 400),
				Stops: []ui.GradientStop{
					{Color: style.RGBA(255, 255, 255, 0.22), At: 0},
					{Color: style.RGBA(255, 255, 255, 0), At: 0.74},
				},
			}, radius)
		}
		paintLiquidGlassBevel(pt, r, radius, p, false)
		return
	}
	if p.Spring {
		if glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
			drawSpringIslandBg(pt, r, p.Dark, radius)
			return
		}
		tintA := scaleGlassTint(0.80, p.GlassLevel)
		if p.Dark {
			tintA = scaleGlassTint(0.82, p.GlassLevel)
			pt.Fill(r, style.Hex("#171E32").Alpha(tintA), radius)
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.94, Y: 0.94},
				Radius: max(r.W*0.44, 360),
				Stops: []ui.GradientStop{
					{Color: style.Hex("#6F7EE8").Alpha(0.13), At: 0},
					{Color: style.Hex("#E48BA4").Alpha(0.075), At: 0.45},
					{Color: style.Hex("#6F7EE8").Alpha(0), At: 0.74},
				},
			}, radius)
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.08, Y: 0.04},
				Radius: max(r.W*0.38, 300),
				Stops: []ui.GradientStop{
					{Color: style.Hex("#29B2A1").Alpha(0.11), At: 0},
					{Color: style.Hex("#29B2A1").Alpha(0), At: 0.68},
				},
			}, radius)
		} else {
			pt.Fill(r, style.Hex("#FCFBF8").Alpha(tintA), radius)
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.94, Y: 0.94},
				Radius: max(r.W*0.48, 420),
				Stops: []ui.GradientStop{
					{Color: style.Hex("#7484EC").Alpha(0.095), At: 0},
					{Color: style.Hex("#E78FA8").Alpha(0.06), At: 0.44},
					{Color: style.Hex("#7484EC").Alpha(0), At: 0.74},
				},
			}, radius)
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.08, Y: 0.04},
				Radius: max(r.W*0.42, 340),
				Stops: []ui.GradientStop{
					{Color: style.Hex("#52DEC9").Alpha(0.09), At: 0},
					{Color: style.Hex("#52DEC9").Alpha(0), At: 0.70},
				},
			}, radius)
		}
		paintLiquidGlassBevel(pt, r, radius, p, false)
		return
	}
	if p.Nebula {
		if glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
			if p.Dark {
				pt.Fill(r, style.RGB(18, 15, 40), radius)
			} else {
				pt.Fill(r, style.Hex("#F7F5FD"), radius)
			}
			return
		}
		if p.Dark {
			tintA := scaleGlassTint(0.80, p.GlassLevel)
			pt.Fill(r, style.RGB(18, 15, 40).Alpha(tintA), radius)
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.92, Y: 0.92},
				Radius: max(r.W*0.44, 360),
				Stops: []ui.GradientStop{
					{Color: style.Hex("#0891B2").Alpha(0.11), At: 0},
					{Color: style.Hex("#0891B2").Alpha(0), At: 0.72},
				},
			}, radius)
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.08, Y: 0.04},
				Radius: max(r.W*0.38, 300),
				Stops: []ui.GradientStop{
					{Color: style.Hex("#6D28D9").Alpha(0.10), At: 0},
					{Color: style.Hex("#6D28D9").Alpha(0), At: 0.70},
				},
			}, radius)
			paintLiquidGlassBevel(pt, r, radius, p, false)
			return
		}
		tintA := scaleGlassTint(0.78, p.GlassLevel)
		pt.Fill(r, style.RGB(255, 255, 255).Alpha(tintA), radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.94, Y: 0.94},
			Radius: max(r.W*0.44, 380),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#A5F3FC").Alpha(0.14), At: 0},
				{Color: style.Hex("#A5F3FC").Alpha(0), At: 0.72},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.04},
			Radius: max(r.W*0.38, 320),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#C4B5FD").Alpha(0.13), At: 0},
				{Color: style.Hex("#C4B5FD").Alpha(0), At: 0.70},
			},
		}, radius)
		paintLiquidGlassBevel(pt, r, radius, p, false)
		return
	}
	if p.Dark {
		pt.Fill(r, p.Canvas.Mix(p.Surface, 0.55), radius)
		return
	}
	pt.Fill(r, p.Canvas, radius)
}

// drawSpringBackdropRounded paints the FireFly daylight
// luminous silk canvas: ivory-pearl wash, crystal-mint morning glow, warm champagne-gold
// bloom, iris-periwinkle & peach-rose bottom horizon, and faint 32px stationery plaid grid.
func drawSpringBackdropRounded(pt *ui.Painter, r ui.Rect, dark bool, radius float32) {
	drawSpringBackdropRoundedScaled(pt, r, dark, radius, 1)
}

func drawSpringBackdropRoundedScaled(pt *ui.Painter, r ui.Rect, dark bool, radius, pixelScale float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if pixelScale <= 0 {
		pixelScale = 1
	}
	if dark {
		pt.FillGradient(r, ui.LinearGradient{
			From:  style.Hex("#111525"),
			To:    style.Hex("#171E35"),
			Angle: 145,
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.02},
			Radius: max(r.W*0.48, 420),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#248F83").Alpha(0.14), At: 0},
				{Color: style.Hex("#248F83").Alpha(0), At: 0.70},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.58, Y: 1.02},
			Radius: max(r.W*0.56, 480),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#6674D4").Alpha(0.15), At: 0},
				{Color: style.Hex("#D17D96").Alpha(0.08), At: 0.44},
				{Color: style.Hex("#6674D4").Alpha(0), At: 0.76},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.92, Y: 0.06},
			Radius: max(r.W*0.34, 320),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#CBB27D").Alpha(0.075), At: 0},
				{Color: style.Hex("#CBB27D").Alpha(0), At: 0.68},
			},
		}, radius)
	} else {
		// L0 Outer Luminous Silk Tray (#F5F3EC -> #EFECE4) with balanced, wide-feathered
		// Firefly crystal-mint, champagne-gold, and iris-periwinkle/peach-rose washes.
		pt.FillGradient(r, ui.LinearGradient{
			From:  style.Hex("#F5F3EC"),
			To:    style.Hex("#EFECE4"),
			Angle: 145,
		}, radius)
		// Wide top-left crystal-mint morning glow (broad feather avoids localized muddy patch)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.10, Y: 0.02},
			Radius: max(r.W*0.50, 460),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#52DEC9").Alpha(0.15), At: 0},
				{Color: style.Hex("#52DEC9").Alpha(0), At: 0.76},
			},
		}, radius)
		// Upper-right warm champagne-gold sunlight wash balancing top luminance left-to-right
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.84, Y: 0.06},
			Radius: max(r.W*0.40, 380),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#E5C787").Alpha(0.11), At: 0},
				{Color: style.Hex("#E5C787").Alpha(0), At: 0.72},
			},
		}, radius)
		// Bottom-right Firefly iris-periwinkle & peach-rose starlight horizon
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.90, Y: 0.96},
			Radius: max(r.W*0.56, 520),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#7484EC").Alpha(0.14), At: 0},
				{Color: style.Hex("#E78FA8").Alpha(0.095), At: 0.44},
				{Color: style.Hex("#7484EC").Alpha(0), At: 0.78},
			},
		}, radius)

		// Fine 32px antique-gold stationery plaid weave across the tray
		if radius == 0 {
			step := float32(32) * pixelScale
			lineW := max(float32(1), pixelScale)
			lineCol := style.Hex("#B8904C").Alpha(0.038)
			for x := r.X + step; x < r.X+r.W; x += step {
				pt.Fill(ui.Rect{X: x, Y: r.Y, W: lineW, H: r.H}, lineCol, 0)
			}
			for y := r.Y + step; y < r.Y+r.H; y += step {
				pt.Fill(ui.Rect{X: r.X, Y: y, W: r.W, H: lineW}, lineCol, 0)
			}
		}
	}
}

// drawSpringIslandBg paints the L1 Elevated Floating Ivory Porcelain Stage Island
// (#FCFBF8 in Light / #171E32 in Dark with soft, luminous Firefly corner washes).
func drawSpringIslandBg(pt *ui.Painter, r ui.Rect, dark bool, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if dark {
		pt.Fill(r, style.Hex("#171E32"), radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.94, Y: 0.94},
			Radius: max(r.W*0.44, 360),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#6F7EE8").Alpha(0.14), At: 0},
				{Color: style.Hex("#E48BA4").Alpha(0.08), At: 0.45},
				{Color: style.Hex("#6F7EE8").Alpha(0), At: 0.74},
			},
		}, radius)
		fillAmbientGradient(pt, r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.04},
			Radius: max(r.W*0.38, 300),
			Stops: []ui.GradientStop{
				{Color: style.Hex("#29B2A1").Alpha(0.12), At: 0},
				{Color: style.Hex("#29B2A1").Alpha(0), At: 0.68},
			},
		}, radius)
		return
	}
	pt.Fill(r, style.Hex("#FCFBF8"), radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.94, Y: 0.94},
		Radius: max(r.W*0.48, 420),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#7484EC").Alpha(0.105), At: 0},
			{Color: style.Hex("#E78FA8").Alpha(0.065), At: 0.44},
			{Color: style.Hex("#7484EC").Alpha(0), At: 0.74},
		},
	}, radius)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.08, Y: 0.04},
		Radius: max(r.W*0.42, 340),
		Stops: []ui.GradientStop{
			{Color: style.Hex("#52DEC9").Alpha(0.095), At: 0},
			{Color: style.Hex("#52DEC9").Alpha(0), At: 0.70},
		},
	}, radius)
}

// ─── Agent Color System (Spec Section 3.2, R-09 ~ R-14) ───

// agentHueSlots defines the 12 evenly spaced hue slots (30° apart) for dynamic agents.
var agentHueSlots = [12]int{10, 40, 70, 100, 130, 160, 190, 220, 250, 280, 310, 340}

type agentColorSpec struct {
	Acc        style.Color // readable accent text / active highlight (darkened in Light for >=5:1)
	Acc2       style.Color // brand fill / border color (shared across Dark & Light)
	Tile       style.Color // icon tile background
	GradFrom   style.Color // slider & capsule gradient start
	GradTo     style.Color // slider & capsule gradient end
	LogoMono   style.Color // tint for monochrome logos (OpenAI: #E8FFF6 dark / #065F46 light)
	RainbowRim bool        // AGY signature 3-stop gradient tile rim
	Hue        int
}

func circularHueDist(a, b int) int {
	d := ((a-b)%360 + 360) % 360
	if d > 180 {
		d = 360 - d
	}
	return d
}

// allocateAgentHue assigns a hue to an agent ID using its optional BrandHue or
// crc32.ChecksumIEEE(id) % 12 into agentHueSlots, shifting to the nearest open
// slot if within 20° of any already-used hue.
func allocateAgentHue(id string, brandHue *int, usedHues []int) int {
	norm := strings.ToLower(strings.TrimSpace(id))
	var base int
	if brandHue != nil {
		base = ((*brandHue % 360) + 360) % 360
	} else {
		slotIdx := int(crc32.ChecksumIEEE([]byte(norm)) % uint32(len(agentHueSlots)))
		base = agentHueSlots[slotIdx]
	}
	conflicts := func(h int) bool {
		for _, u := range usedHues {
			if circularHueDist(h, u) < 20 {
				return true
			}
		}
		return false
	}
	if !conflicts(base) {
		return base
	}
	bestSlot := -1
	bestDist := 361
	for _, slot := range agentHueSlots {
		if conflicts(slot) {
			continue
		}
		d := circularHueDist(base, slot)
		if d < bestDist {
			bestDist = d
			bestSlot = slot
		}
	}
	if bestSlot >= 0 {
		return bestSlot
	}
	// Fallback when all 12 slots are crowded: pick the slot maximizing distance to nearest used hue.
	bestMinDist := -1
	bestSlot = agentHueSlots[0]
	for _, slot := range agentHueSlots {
		minD := 360
		for _, u := range usedHues {
			if d := circularHueDist(slot, u); d < minD {
				minD = d
			}
		}
		if minD > bestMinDist {
			bestMinDist = minD
			bestSlot = slot
		}
	}
	return bestSlot
}

// hslColor converts HSL (h in degrees [0,360), s and l in [0,1]) to sRGB ui.Color.
func hslColor(h, s, l float64) style.Color {
	h = math.Mod(h, 360)
	if h < 0 {
		h += 360
	}
	c := (1 - math.Abs(2*l-1)) * s
	x := c * (1 - math.Abs(math.Mod(h/60, 2)-1))
	m := l - c/2
	var rf, gf, bf float64
	switch {
	case h < 60:
		rf, gf, bf = c, x, 0
	case h < 120:
		rf, gf, bf = x, c, 0
	case h < 180:
		rf, gf, bf = 0, c, x
	case h < 240:
		rf, gf, bf = 0, x, c
	case h < 300:
		rf, gf, bf = x, 0, c
	default:
		rf, gf, bf = c, 0, x
	}
	r := uint8(math.Round(math.Max(0, math.Min(1, rf+m)) * 255))
	g := uint8(math.Round(math.Max(0, math.Min(1, gf+m)) * 255))
	b := uint8(math.Round(math.Max(0, math.Min(1, bf+m)) * 255))
	return style.RGB(r, g, b)
}

func relativeLuminance(c style.Color) float64 {
	lin := func(u uint8) float64 {
		v := float64(u) / 255.0
		if v <= 0.03928 {
			return v / 12.92
		}
		return math.Pow((v+0.055)/1.055, 2.4)
	}
	return 0.2126*lin(c.R) + 0.7152*lin(c.G) + 0.0722*lin(c.B)
}

// contrastRatio computes WCAG 2.1 contrast ratio between two opaque colors.
func contrastRatio(a, b style.Color) float64 {
	l1 := relativeLuminance(a)
	l2 := relativeLuminance(b)
	if l1 < l2 {
		l1, l2 = l2, l1
	}
	return (l1 + 0.05) / (l2 + 0.05)
}

var lightPanelOpaqueRef = style.Hex("#F3F2F8")

// solveLightAgentAcc returns HSL(h, 0.70, L) with the maximum L <= 0.50 achieving
// contrast ratio >= 5.0 against the opaque light panel (#F3F2F8).
func solveLightAgentAcc(h float64) style.Color {
	lo, hi := 0.12, 0.50
	for i := 0; i < 32; i++ {
		mid := (lo + hi) / 2
		if contrastRatio(hslColor(h, 0.70, mid), lightPanelOpaqueRef) >= 5.0 {
			lo = mid
		} else {
			hi = mid
		}
	}
	return hslColor(h, 0.70, lo)
}

// agentColorsFromHue derives Dark or Light colors from hue h using Section 3.2 HSL formulas.
func agentColorsFromHue(h int, dark bool) agentColorSpec {
	hf := float64(((h % 360) + 360) % 360)
	acc2 := hslColor(hf, 0.60, 0.52)
	if dark {
		acc := hslColor(hf, 0.72, 0.68)
		return agentColorSpec{
			Acc:      acc,
			Acc2:     acc2,
			Tile:     hslColor(hf, 0.42, 0.12),
			GradFrom: hslColor(hf, 0.60, 0.45),
			GradTo:   hslColor(hf+18, 0.80, 0.74),
			LogoMono: acc,
			Hue:      int(hf),
		}
	}
	acc := solveLightAgentAcc(hf)
	return agentColorSpec{
		Acc:      acc,
		Acc2:     acc2,
		Tile:     hslColor(hf, 0.60, 0.94),
		GradFrom: hslColor(hf, 0.65, 0.40),
		GradTo:   hslColor(hf+18, 0.70, 0.55),
		LogoMono: acc,
		Hue:      int(hf),
	}
}

// agentColors returns the exact Dark or Light color tokens for an agent ID.
// The three official agents use fixed brand tokens (R-09); any registered or custom agent
// derives its hue via BrandHue or crc32(id)%12 with 20° collision avoidance (R-10, R-11).
func agentColors(id string, dark bool) agentColorSpec {
	norm := strings.ToLower(strings.TrimSpace(id))
	switch norm {
	case "codex":
		if dark {
			return agentColorSpec{
				Acc:      style.Hex("#2DD4A4"),
				Acc2:     style.Hex("#10A37F"),
				Tile:     style.Hex("#0E211B"),
				GradFrom: style.Hex("#10A37F"),
				GradTo:   style.Hex("#5EEAD4"),
				LogoMono: style.Hex("#9BCDBE"),
				Hue:      160,
			}
		}
		return agentColorSpec{
			Acc:      style.Hex("#0A7456"),
			Acc2:     style.Hex("#10A37F"),
			Tile:     style.Hex("#E2F5EE"),
			GradFrom: style.Hex("#0E8F6E"),
			GradTo:   style.Hex("#22B8A0"),
			LogoMono: style.Hex("#276A58"),
			Hue:      160,
		}
	case "claude":
		if dark {
			return agentColorSpec{
				Acc:      style.Hex("#E8875F"),
				Acc2:     style.Hex("#D97757"),
				Tile:     style.Hex("#2A1611"),
				GradFrom: style.Hex("#C2603E"),
				GradTo:   style.Hex("#F4B183"),
				LogoMono: style.Hex("#E8875F"),
				Hue:      18,
			}
		}
		return agentColorSpec{
			Acc:      style.Hex("#A64824"),
			Acc2:     style.Hex("#D97757"),
			Tile:     style.Hex("#FBEAE2"),
			GradFrom: style.Hex("#B5532F"),
			GradTo:   style.Hex("#E8875F"),
			LogoMono: style.Hex("#A64824"),
			Hue:      18,
		}
	case "agy":
		if dark {
			return agentColorSpec{
				Acc:        style.Hex("#7C9BFF"),
				Acc2:       style.Hex("#4285F4"),
				Tile:       style.Hex("#111A33"),
				GradFrom:   style.Hex("#4285F4"),
				GradTo:     style.Hex("#A78BFA"),
				LogoMono:   style.Hex("#7C9BFF"),
				RainbowRim: true,
				Hue:        228,
			}
		}
		return agentColorSpec{
			Acc:        style.Hex("#3A56D4"),
			Acc2:       style.Hex("#4285F4"),
			Tile:       style.Hex("#E6EBFD"),
			GradFrom:   style.Hex("#3B6FE0"),
			GradTo:     style.Hex("#7C3AED"),
			LogoMono:   style.Hex("#3A56D4"),
			RainbowRim: true,
			Hue:        228,
		}
	case "pi":
		if dark {
			return agentColorSpec{
				Acc:      style.Hex("#C084FC"),
				Acc2:     style.Hex("#A855F7"),
				Tile:     style.Hex("#1F1233"),
				GradFrom: style.Hex("#9333EA"),
				GradTo:   style.Hex("#E879F9"),
				LogoMono: style.Hex("#C084FC"),
				Hue:      288,
			}
		}
		return agentColorSpec{
			Acc:      style.Hex("#7E22CE"),
			Acc2:     style.Hex("#9333EA"),
			Tile:     style.Hex("#F3E8FF"),
			GradFrom: style.Hex("#7E22CE"),
			GradTo:   style.Hex("#C026D3"),
			LogoMono: style.Hex("#7E22CE"),
			Hue:      288,
		}
	case "dim":
		if dark {
			return agentColorSpec{
				Acc:      style.Hex("#4ADE80"),
				Acc2:     style.Hex("#22C55E"),
				Tile:     style.Hex("#0D2618"),
				GradFrom: style.Hex("#16A34A"),
				GradTo:   style.Hex("#4ADE80"),
				LogoMono: style.Hex("#4ADE80"),
				Hue:      138,
			}
		}
		return agentColorSpec{
			Acc:      style.Hex("#15803D"),
			Acc2:     style.Hex("#16A34A"),
			Tile:     style.Hex("#DCFCE7"),
			GradFrom: style.Hex("#15803D"),
			GradTo:   style.Hex("#22C55E"),
			LogoMono: style.Hex("#15803D"),
			Hue:      138,
		}
	case "opencode":
		if dark {
			return agentColorSpec{
				Acc:      style.Hex("#ECEAF8"),
				Acc2:     style.Hex("#B4AED6"),
				Tile:     style.Hex("#1A1730"),
				GradFrom: style.Hex("#9B95BE"),
				GradTo:   style.Hex("#ECEAF8"),
				LogoMono: style.Hex("#C4B9DE"),
				Hue:      250,
			}
		}
		return agentColorSpec{
			Acc:      style.Hex("#1C1838"),
			Acc2:     style.Hex("#4F4970"),
			Tile:     style.Hex("#ECEAF5"),
			GradFrom: style.Hex("#4F4970"),
			GradTo:   style.Hex("#1C1838"),
			LogoMono: style.Hex("#51466C"),
			Hue:      250,
		}
	}

	// Dynamic agent: reserve official + preceding registered hues in registry order.
	used := []int{160, 18, 228, 288, 138}
	var brandHue *int
	for _, desc := range domain.RegisteredRuntimes() {
		if desc.ID == "codex" || desc.ID == "claude" || desc.ID == "agy" || desc.ID == "pi" || desc.ID == "dim" {
			continue
		}
		h := allocateAgentHue(desc.ID, desc.BrandHue, used)
		if desc.ID == norm {
			return agentColorsFromHue(h, dark)
		}
		used = append(used, h)
	}
	if desc, ok := domain.RuntimeByID(norm); ok {
		brandHue = desc.BrandHue
	}
	h := allocateAgentHue(norm, brandHue, used)
	return agentColorsFromHue(h, dark)
}
