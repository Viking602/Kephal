package ui

import (
	"hash/crc32"
	"hash/fnv"
	"math"
	"strconv"
	"strings"
	"sync"
	"unicode"

	"akivli/internal/domain"
	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

type themePreset struct {
	ID, Name, Swatch string
}

var themePresets = []themePreset{
	{ID: "spring-missive", Name: "萤光手信 · Spring", Swatch: "#24B3A2"},
	{ID: "nebula", Name: "Nebula Glass", Swatch: "#8b5cf6"},
	{ID: "t3-code", Name: "T3 Code", Swatch: "#6d8dff"},
	{ID: "astral", Name: "Astral", Swatch: "#4f46e5"},
	{ID: "ocean", Name: "Ocean", Swatch: "#38bdf8"},
	{ID: "grove", Name: "Grove", Swatch: "#34d399"},
	{ID: "ember", Name: "Ember", Swatch: "#f59e0b"},
	{ID: "iris", Name: "Iris", Swatch: "#a78bfa"},
}

type palette struct {
	Dark   bool
	Nebula bool
	Spring bool

	Canvas        ui.Color
	Bg2           ui.Color
	Toolbar       ui.Color
	ToolbarBorder ui.Color

	Sidebar            ui.Color
	SidebarBorder      ui.Color
	SidebarControl     ui.Color
	SidebarRowHover    ui.Color
	SidebarRowSelected ui.Color

	Surface        ui.Color
	SurfaceRaised  ui.Color
	PanelOpaque    ui.Color
	SurfaceHover   ui.Color
	SurfacePressed ui.Color

	Border       ui.Color
	BorderSubtle ui.Color
	BorderStrong ui.Color
	Focus        ui.Color

	Text           ui.Color
	TextMuted      ui.Color
	TextSubtle     ui.Color
	MultiplierText ui.Color
	IconMuted      ui.Color

	Accent        ui.Color
	AccentFill    ui.Color
	AccentFg      ui.Color
	AccentSurface ui.Color
	Accent2       ui.Color
	Accent2Fill   ui.Color

	Primary        ui.Color
	PrimaryFill    ui.Color
	PrimaryFg      ui.Color
	PrimaryHover   ui.Color
	PrimaryPressed ui.Color

	MessageSurface ui.Color
	MessageBorder  ui.Color
	CodeBg         ui.Color
	CodeBorder     ui.Color

	Success        ui.Color
	SuccessSurface ui.Color
	Warning        ui.Color
	WarningFill    ui.Color
	WarningSurface ui.Color
	Danger         ui.Color
	DangerSurface  ui.Color
	Info           ui.Color
	InfoSurface    ui.Color

	// V1 Breathing Trace (tool-calls-v3 §5.10) tokens
	RunAccent   ui.Color // --st-run: #2563EB (light) / #60A5FA (dark)
	OkText      ui.Color // --ok:     #047857 (light) / #34D399 (dark)
	DiffAdd     ui.Color // --add:    #047857 (light) / #34D399 (dark)
	DiffDel     ui.Color // --del:    #BE123C (light) / #FB7185 (dark)
	FailAccent  ui.Color // --st-fail:#BE123C (light) / #F87171 (dark)
	WaitAccent  ui.Color // --st-wait:#9A4A06 (light) / #FBBF24 (dark)
	HighlightBg ui.Color // --hl:     rgba(37,99,235,.10) / rgba(96,165,250,.16)

	TerminalBg     ui.Color
	TerminalFg     ui.Color
	TerminalCursor ui.Color

	Shadow ui.Color

	UltraGrad [3]ui.Color
	FocusGrad [3]ui.Color
	SendGrad  [2]ui.Color

	Transition ui.ElementTransition
}

var (
	themeConfigsOnce sync.Once
	themeConfigs     map[string]*ltheme.Config
)

func initThemeConfigs() {
	themeConfigsOnce.Do(func() {
		ensureAppFontsRegistered()
		themeConfigs = make(map[string]*ltheme.Config, len(themePresets))
		for _, preset := range themePresets {
			lp := resolvePalette(preset.ID, false, ui.Preferences{})
			dp := resolvePalette(preset.ID, true, ui.Preferences{})
			cfg := ltheme.NewConfig(lobeTokensFrom(lp), lobeTokensFrom(dp))
			cfg.Theme(false).Font = defaultUIFont
			cfg.Theme(true).Font = defaultUIFont
			themeConfigs[preset.ID] = cfg
		}
	})
}

func themeConfigFor(preset string) *ltheme.Config {
	initThemeConfigs()
	if cfg, ok := themeConfigs[preset]; ok {
		return cfg
	}
	return themeConfigs["nebula"]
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
		tk.Fill = ui.RGBA(255, 255, 255, 0.14)
		tk.FillSecondary = ui.RGBA(255, 255, 255, 0.09)
		tk.FillTertiary = ui.RGBA(255, 255, 255, 0.055)
		tk.FillQuaternary = ui.RGBA(255, 255, 255, 0.03)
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
		if p.Spring {
			tk.Fill = ui.RGBA(35, 41, 53, 0.095)
			tk.FillSecondary = ui.RGBA(35, 41, 53, 0.06)
			tk.FillTertiary = ui.RGBA(35, 41, 53, 0.038)
			tk.FillQuaternary = ui.RGBA(35, 41, 53, 0.022)
		} else if p.Nebula {
			tk.Fill = ui.RGBA(34, 26, 82, 0.12)
			tk.FillSecondary = ui.RGBA(34, 26, 82, 0.08)
			tk.FillTertiary = ui.RGBA(34, 26, 82, 0.05)
			tk.FillQuaternary = ui.RGBA(34, 26, 82, 0.03)
		} else {
			tk.Fill = ui.RGBA(18, 18, 28, 0.12)
			tk.FillSecondary = ui.RGBA(18, 18, 28, 0.075)
			tk.FillTertiary = ui.RGBA(18, 18, 28, 0.045)
			tk.FillQuaternary = ui.RGBA(18, 18, 28, 0.025)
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

	tk.BorderRadius = 8
	tk.BorderRadiusLG = 12
	tk.BorderRadiusSM = 6
	tk.BorderRadiusXS = 4
	return tk
}

func (s *desktop) isDark(c *ui.Context) bool {
	switch s.prefs.Appearance {
	case "dark":
		return true
	case "light":
		return false
	default:
		if base := c.Theme(); base != nil {
			return base.Dark
		}
		return true
	}
}

func (s *desktop) applyTheme(c *ui.Context) (*ltheme.Tokens, palette) {
	dark := s.isDark(c)
	cfg := themeConfigFor(s.prefs.Theme)
	c.SetTheme(cfg.Theme(dark))
	p := resolvePalette(s.prefs.Theme, dark, c.Preferences())
	themeKey := s.prefs.Theme + "|" + strconv.FormatBool(dark)
	if s.lastThemeKey != "" && s.lastThemeKey != themeKey {
		// Snap color transitions instantaneously on appearance/theme switches so
		// cards and buttons never flash old light/dark backgrounds behind new text.
		p.Transition = ui.ElementTransition{Duration: -1, Colors: true}
	} else {
		p.Transition = uiButtonTransition
	}
	s.lastThemeKey = themeKey
	return ltheme.TokensOf(c), p
}

func resolvePalette(preset string, dark bool, prefs ui.Preferences) palette {
	if preset == "" {
		preset = "nebula"
	}
	var p palette
	p.Dark = dark
	if dark {
		p = palette{
			Dark:               true,
			Canvas:             ui.Hex("#0e0e11"),
			Bg2:                ui.Hex("#0e0e11"),
			Toolbar:            ui.Hex("#0e0e11"),
			ToolbarBorder:      ui.Hex("#1e1e26"),
			Sidebar:            ui.Hex("#0a0a0d"),
			SidebarBorder:      ui.Hex("#1b1b22"),
			SidebarControl:     ui.Hex("#15151a"),
			SidebarRowHover:    ui.Hex("#141419"),
			SidebarRowSelected: ui.Hex("#1a1a21"),
			Surface:            ui.Hex("#141419"),
			SurfaceRaised:      ui.Hex("#18181f"),
			PanelOpaque:        ui.Hex("#18181f"),
			SurfaceHover:       ui.Hex("#202028"),
			SurfacePressed:     ui.Hex("#292933"),
			Border:             ui.Hex("#24242d"),
			BorderSubtle:       ui.Hex("#1b1b22"),
			BorderStrong:       ui.Hex("#343440"),
			Text:               ui.Hex("#f4f4f5"),
			TextMuted:          ui.Hex("#a1a1aa"),
			TextSubtle:         ui.Hex("#6b6b76"),
			MultiplierText:     ui.Hex("#55507A"),
			IconMuted:          ui.Hex("#858592"),
			Accent:             ui.Hex("#7c8dff"),
			AccentFill:         ui.Hex("#7c8dff"),
			AccentFg:           ui.Hex("#ffffff"),
			Accent2:            ui.Hex("#F472B6"),
			Accent2Fill:        ui.Hex("#F472B6"),
			Primary:            ui.Hex("#fafafa"),
			PrimaryFill:        ui.Hex("#fafafa"),
			PrimaryFg:          ui.Hex("#0e0e11"),
			PrimaryHover:       ui.Hex("#e4e4e7"),
			PrimaryPressed:     ui.Hex("#d4d4d8"),
			MessageSurface:     ui.Hex("#16161c"),
			MessageBorder:      ui.Hex("#24242d"),
			CodeBg:             ui.Hex("#0b0b0e"),
			CodeBorder:         ui.Hex("#202028"),
			Success:            ui.Hex("#34d399"),
			Warning:            ui.Hex("#fbbf24"),
			WarningFill:        ui.Hex("#fbbf24"),
			Danger:             ui.Hex("#f87171"),
			Info:               ui.Hex("#60a5fa"),
			TerminalBg:         ui.Hex("#08080b"),
			TerminalFg:         ui.Hex("#ececef"),
			Shadow:             ui.RGBA(0, 0, 0, 0.48),
			UltraGrad:          [3]ui.Color{ui.Hex("#8B5CF6"), ui.Hex("#F472B6"), ui.Hex("#FBBF24")},
			FocusGrad:          [3]ui.Color{ui.Hex("#8B5CF6"), ui.Hex("#22D3EE"), ui.Hex("#F472B6")},
			SendGrad:           [2]ui.Color{ui.Hex("#8B5CF6"), ui.Hex("#22D3EE")},
		}
		switch preset {
		case "spring-missive":
			p.Nebula = true
			p.Spring = true
			p.Canvas = ui.Hex("#121626")
			p.Bg2 = ui.Hex("#171E35")
			p.Toolbar = ui.RGBA(18, 22, 38, 0.56)
			p.ToolbarBorder = ui.RGBA(229, 199, 135, 0.16)
			p.Sidebar = ui.RGBA(16, 20, 35, 0.82)
			p.SidebarBorder = ui.RGBA(229, 199, 135, 0.16)
			p.SidebarControl = ui.RGBA(255, 255, 255, 0.06)
			p.SidebarRowHover = ui.RGBA(255, 255, 255, 0.08)
			p.SidebarRowSelected = ui.RGBA(36, 179, 162, 0.14)
			p.Surface = ui.RGBA(255, 255, 255, 0.055)
			p.SurfaceRaised = ui.RGBA(255, 255, 255, 0.085)
			p.PanelOpaque = ui.Hex("#181E32")
			p.SurfaceHover = ui.RGBA(255, 255, 255, 0.10)
			p.SurfacePressed = ui.RGBA(255, 255, 255, 0.15)
			p.Border = ui.RGBA(255, 255, 255, 0.11)
			p.BorderSubtle = ui.RGBA(255, 255, 255, 0.07)
			p.BorderStrong = ui.RGBA(229, 199, 135, 0.28)
			p.Text = ui.Hex("#F6F4EC")
			p.TextMuted = ui.Hex("#B8C0D4")
			p.TextSubtle = ui.Hex("#828BA3")
			p.MultiplierText = ui.Hex("#75809C")
			p.IconMuted = ui.Hex("#BAC3D8")
			p.Primary = ui.Hex("#4FE2CD")
			p.PrimaryFill = ui.Hex("#24B3A2")
			p.PrimaryFg = ui.Hex("#FFFFFF")
			p.PrimaryHover = ui.Hex("#32C7B5")
			p.PrimaryPressed = ui.Hex("#1D9889")
			p.Accent = ui.Hex("#4FE2CD")
			p.AccentFill = ui.Hex("#24B3A2")
			p.AccentFg = ui.Hex("#FFFFFF")
			p.Accent2 = ui.Hex("#E5C787")
			p.Accent2Fill = ui.Hex("#D9B873")
			p.Warning = ui.Hex("#F2C97D")
			p.WarningFill = ui.Hex("#E5B863")
			p.Success = ui.Hex("#42D9A8")
			p.Danger = ui.Hex("#F27A97")
			p.Info = ui.Hex("#8C9AF8")
			p.MessageSurface = ui.RGBA(36, 179, 162, 0.22)
			p.MessageBorder = ui.RGBA(88, 228, 206, 0.28)
			p.CodeBg = ui.RGBA(11, 14, 24, 0.72)
			p.CodeBorder = ui.RGBA(229, 199, 135, 0.16)
			p.TerminalBg = ui.RGBA(10, 13, 22, 0.88)
			p.TerminalFg = ui.Hex("#E4EAF6")
			p.Shadow = ui.RGBA(0, 0, 0, 0.60)
			p.UltraGrad = [3]ui.Color{ui.Hex("#7E8DF2"), ui.Hex("#E88FA9"), ui.Hex("#E5C787")}
			p.FocusGrad = [3]ui.Color{ui.Hex("#24B3A2"), ui.Hex("#E5C787"), ui.Hex("#7E8DF2")}
			p.SendGrad = [2]ui.Color{ui.Hex("#22B5A3"), ui.Hex("#66E8D4")}
		case "nebula":
			p.Nebula = true
			p.Canvas = ui.Hex("#110E24")
			p.Bg2 = ui.Hex("#0C1426")
			p.Toolbar = ui.RGBA(17, 14, 36, 0.30)
			p.ToolbarBorder = ui.RGBA(255, 255, 255, 0.10)
			p.Sidebar = ui.RGBA(255, 255, 255, 0.055)
			p.SidebarBorder = ui.RGBA(255, 255, 255, 0.10)
			p.SidebarControl = ui.RGBA(255, 255, 255, 0.06)
			p.SidebarRowHover = ui.RGBA(255, 255, 255, 0.10)
			p.SidebarRowSelected = ui.RGBA(255, 255, 255, 0.09)
			p.Surface = ui.RGBA(255, 255, 255, 0.06)
			p.SurfaceRaised = ui.RGBA(255, 255, 255, 0.09)
			p.PanelOpaque = ui.RGB(20, 16, 44) // rgba(20,16,44,1) — opaque floating panel (R-05)
			p.SurfaceHover = ui.RGBA(255, 255, 255, 0.10)
			p.SurfacePressed = ui.RGBA(255, 255, 255, 0.14)
			p.Border = ui.RGBA(255, 255, 255, 0.10)
			p.BorderSubtle = ui.RGBA(255, 255, 255, 0.07)
			p.BorderStrong = ui.RGBA(255, 255, 255, 0.18)
			p.Text = ui.Hex("#F3F1FF")
			p.TextMuted = ui.Hex("#B4AED6")
			p.TextSubtle = ui.Hex("#7C76A3")
			p.MultiplierText = ui.Hex("#55507A")
			p.IconMuted = ui.Hex("#C9C2F2")
			p.Primary = ui.Hex("#8B5CF6")
			p.PrimaryFill = ui.Hex("#8B5CF6")
			p.PrimaryFg = ui.Hex("#FFFFFF")
			p.PrimaryHover = ui.Hex("#9B72F8")
			p.PrimaryPressed = ui.Hex("#7C3AED")
			p.Accent = ui.Hex("#22D3EE")
			p.AccentFill = ui.Hex("#22D3EE")
			p.AccentFg = ui.Hex("#FFFFFF")
			p.Accent2 = ui.Hex("#F472B6")
			p.Accent2Fill = ui.Hex("#F472B6")
			p.Warning = ui.Hex("#FBBF24")
			p.WarningFill = ui.Hex("#FBBF24")
			p.Success = ui.Hex("#34D399")
			p.Danger = ui.Hex("#FB7185")
			p.Info = ui.Hex("#22D3EE")
			p.MessageSurface = ui.RGBA(139, 92, 246, 0.28)
			p.MessageBorder = ui.RGBA(255, 255, 255, 0.15)
			p.CodeBg = ui.RGBA(8, 6, 20, 0.55)
			p.CodeBorder = ui.RGBA(255, 255, 255, 0.10)
			p.TerminalBg = ui.RGBA(6, 5, 16, 0.78)
			p.TerminalFg = ui.Hex("#C9D3EE")
			p.Shadow = ui.RGBA(0, 0, 0, 0.65)
		case "astral":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#0d1018"), ui.Hex("#0d1018"), ui.Hex("#090b11")
			p.Surface, p.SurfaceRaised = ui.Hex("#141825"), ui.Hex("#191f2f")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#171c2b"), ui.Hex("#151a28"), ui.Hex("#1e2538")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#20273b"), ui.Hex("#28314a")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#262f45"), ui.Hex("#1c2335"), ui.Hex("#374464")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#1d2436"), ui.Hex("#1a2030")
			p.MessageSurface, p.MessageBorder = ui.Hex("#171c2b"), ui.Hex("#28314a")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#0b0e15"), ui.Hex("#20283e"), ui.Hex("#080a0f")
			p.Accent = ui.Hex("#7082ff")
			p.Info = ui.Hex("#22d3ee")
		case "ocean":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#0d121a"), ui.Hex("#0d121a"), ui.Hex("#090d13")
			p.Surface, p.SurfaceRaised = ui.Hex("#131c29"), ui.Hex("#172232")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#162030"), ui.Hex("#15202f"), ui.Hex("#1c2a3e")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#1c2a3e"), ui.Hex("#24354e")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#223248"), ui.Hex("#182538"), ui.Hex("#314866")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#1a273a"), ui.Hex("#172334")
			p.MessageSurface, p.MessageBorder = ui.Hex("#162232"), ui.Hex("#253750")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#0a1018"), ui.Hex("#1c2a3e"), ui.Hex("#080c12")
			p.Accent = ui.Hex("#38bdf8")
		case "grove":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#0d1210"), ui.Hex("#0d1210"), ui.Hex("#090d0b")
			p.Surface, p.SurfaceRaised = ui.Hex("#141c18"), ui.Hex("#18221d")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#17221d"), ui.Hex("#16201b"), ui.Hex("#1e2d26")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#1f2d26"), ui.Hex("#273930")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#24342c"), ui.Hex("#1a2721"), ui.Hex("#334b3f")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#1c2922"), ui.Hex("#18241e")
			p.MessageSurface, p.MessageBorder = ui.Hex("#17221d"), ui.Hex("#263830")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#0b100e"), ui.Hex("#1f2d26"), ui.Hex("#080c0a")
			p.Accent = ui.Hex("#34d399")
		case "ember":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#12100f"), ui.Hex("#12100f"), ui.Hex("#0d0b0a")
			p.Surface, p.SurfaceRaised = ui.Hex("#1b1715"), ui.Hex("#211c1a")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#201b18"), ui.Hex("#1e1917"), ui.Hex("#29221e")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#2a2320"), ui.Hex("#352c28")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#332b27"), ui.Hex("#26201d"), ui.Hex("#493e38")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#28221f"), ui.Hex("#221d1a")
			p.MessageSurface, p.MessageBorder = ui.Hex("#211c19"), ui.Hex("#352c28")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#100d0c"), ui.Hex("#2b2420"), ui.Hex("#0b0908")
			p.Accent = ui.Hex("#f59e0b")
		case "iris":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#100f16"), ui.Hex("#100f16"), ui.Hex("#0b0a10")
			p.Surface, p.SurfaceRaised = ui.Hex("#171522"), ui.Hex("#1d1a2a")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#1c1929"), ui.Hex("#1a1726"), ui.Hex("#252036")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#252136"), ui.Hex("#302a45")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#2e2940"), ui.Hex("#211d30"), ui.Hex("#413a5a")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#231f33"), ui.Hex("#1f1b2d")
			p.MessageSurface, p.MessageBorder = ui.Hex("#1d192b"), ui.Hex("#302a44")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#0d0c13"), ui.Hex("#262236"), ui.Hex("#0a0910")
			p.Accent = ui.Hex("#a78bfa")
		}
	} else {
		p = palette{
			Dark:               false,
			Canvas:             ui.Hex("#ffffff"),
			Bg2:                ui.Hex("#ffffff"),
			Toolbar:            ui.Hex("#ffffff"),
			ToolbarBorder:      ui.Hex("#ebebef"),
			Sidebar:            ui.Hex("#f8f8fa"),
			SidebarBorder:      ui.Hex("#eaeaef"),
			SidebarControl:     ui.Hex("#efeff3"),
			SidebarRowHover:    ui.Hex("#f1f1f5"),
			SidebarRowSelected: ui.Hex("#ffffff"),
			Surface:            ui.Hex("#f5f5f7"),
			SurfaceRaised:      ui.Hex("#ffffff"),
			PanelOpaque:        ui.Hex("#ffffff"),
			SurfaceHover:       ui.Hex("#ececf0"),
			SurfacePressed:     ui.Hex("#e4e4ea"),
			Border:             ui.Hex("#e4e4ea"),
			BorderSubtle:       ui.Hex("#efeff3"),
			BorderStrong:       ui.Hex("#d0d0d9"),
			Text:               ui.Hex("#111114"),
			TextMuted:          ui.Hex("#52525c"),
			TextSubtle:         ui.Hex("#8a8a96"),
			MultiplierText:     ui.Hex("#67618A"),
			IconMuted:          ui.Hex("#71717d"),
			Accent:             ui.Hex("#4f46e5"),
			AccentFill:         ui.Hex("#4f46e5"),
			AccentFg:           ui.Hex("#ffffff"),
			Accent2:            ui.Hex("#BE185D"),
			Accent2Fill:        ui.Hex("#DB2777"),
			Primary:            ui.Hex("#18181b"),
			PrimaryFill:        ui.Hex("#18181b"),
			PrimaryFg:          ui.Hex("#ffffff"),
			PrimaryHover:       ui.Hex("#27272c"),
			PrimaryPressed:     ui.Hex("#09090b"),
			MessageSurface:     ui.Hex("#f5f5f7"),
			MessageBorder:      ui.Hex("#e8e8ee"),
			CodeBg:             ui.Hex("#f9f9fb"),
			CodeBorder:         ui.Hex("#e6e6ec"),
			Success:            ui.Hex("#16a34a"),
			Warning:            ui.Hex("#d97706"),
			WarningFill:        ui.Hex("#F59E0B"),
			Danger:             ui.Hex("#dc2626"),
			Info:               ui.Hex("#2563eb"),
			TerminalBg:         ui.Hex("#f9f9fb"),
			TerminalFg:         ui.Hex("#111114"),
			Shadow:             ui.RGBA(9, 9, 11, 0.06),
			UltraGrad:          [3]ui.Color{ui.Hex("#7C3AED"), ui.Hex("#DB2777"), ui.Hex("#F59E0B")},
			FocusGrad:          [3]ui.Color{ui.Hex("#7C3AED"), ui.Hex("#0891B2"), ui.Hex("#DB2777")},
			SendGrad:           [2]ui.Color{ui.Hex("#7C3AED"), ui.Hex("#0891B2")},
		}
		switch preset {
		case "spring-missive":
			p.Nebula = true
			p.Spring = true
			p.Canvas = ui.Hex("#FCFBF7")
			p.Bg2 = ui.Hex("#F3F1E9")
			p.Toolbar = ui.RGBA(248, 247, 242, 0.78)
			p.ToolbarBorder = ui.RGBA(204, 197, 181, 0.62)
			p.Sidebar = ui.Hex("#F3F1E9")
			p.SidebarBorder = ui.RGBA(204, 197, 181, 0.58)
			p.SidebarControl = ui.RGBA(255, 255, 255, 0.86)
			p.SidebarRowHover = ui.RGBA(255, 255, 255, 0.62)
			p.SidebarRowSelected = ui.Hex("#FFFFFF")
			p.Surface = ui.Hex("#F8F7F2")
			p.SurfaceRaised = ui.Hex("#FFFFFF")
			p.PanelOpaque = ui.Hex("#FAF8F2")
			p.SurfaceHover = ui.Hex("#EEEBE0")
			p.SurfacePressed = ui.Hex("#E6E2D5")
			p.Border = ui.Hex("#E2DED2")
			p.BorderSubtle = ui.Hex("#ECE8DD")
			p.BorderStrong = ui.Hex("#CCC5B5")
			p.Text = ui.Hex("#242A35")
			p.TextMuted = ui.Hex("#515A6A")
			p.TextSubtle = ui.Hex("#60697A")
			p.MultiplierText = ui.Hex("#5E6778")
			p.IconMuted = ui.Hex("#525B6C")
			p.Primary = ui.Hex("#117A6D")
			p.PrimaryFill = ui.Hex("#29B2A1")
			p.PrimaryFg = ui.Hex("#FFFFFF")
			p.PrimaryHover = ui.Hex("#1E9E8F")
			p.PrimaryPressed = ui.Hex("#168476")
			p.Accent = ui.Hex("#117A6D")
			p.AccentFill = ui.Hex("#29B2A1")
			p.AccentFg = ui.Hex("#FFFFFF")
			p.Accent2 = ui.Hex("#8B6320")
			p.Accent2Fill = ui.Hex("#E2C385")
			p.Warning = ui.Hex("#94560A")
			p.WarningFill = ui.Hex("#E2C385")
			p.Success = ui.Hex("#0F7B5A")
			p.Danger = ui.Hex("#BC3658")
			p.Info = ui.Hex("#4A59C4")
			p.MessageSurface = ui.Hex("#E5FAF5")
			p.MessageBorder = ui.RGBA(41, 178, 161, 0.30)
			p.CodeBg = ui.Hex("#FFFFFF")
			p.CodeBorder = ui.Hex("#E2DED2")
			p.TerminalBg = ui.Hex("#FAF8F2")
			p.TerminalFg = ui.Hex("#242A35")
			p.Shadow = ui.RGBA(36, 42, 53, 0.14)
			p.UltraGrad = [3]ui.Color{ui.Hex("#6F7EE8"), ui.Hex("#E48BA4"), ui.Hex("#E2C385")}
			p.FocusGrad = [3]ui.Color{ui.Hex("#29B2A1"), ui.Hex("#E2C385"), ui.Hex("#6F7EE8")}
			p.SendGrad = [2]ui.Color{ui.Hex("#24AB9A"), ui.Hex("#52DEC9")}
		case "nebula":
			p.Nebula = true
			p.Canvas = ui.Hex("#F4F1FF")
			p.Bg2 = ui.Hex("#EEF5FB")
			p.Toolbar = ui.RGBA(255, 255, 255, 0.42)
			p.ToolbarBorder = ui.RGBA(34, 26, 82, 0.10)
			p.Sidebar = ui.RGBA(255, 255, 255, 0.66)
			p.SidebarBorder = ui.RGBA(34, 26, 82, 0.10)
			p.SidebarControl = ui.RGBA(34, 26, 82, 0.04)
			p.SidebarRowHover = ui.RGBA(34, 26, 82, 0.06)
			p.SidebarRowSelected = ui.RGBA(255, 255, 255, 0.90)
			p.Surface = ui.RGBA(255, 255, 255, 0.72)
			p.SurfaceRaised = ui.RGBA(255, 255, 255, 0.90)
			p.PanelOpaque = ui.Hex("#F3F2F8") // opaque floating panel (R-05)
			p.SurfaceHover = ui.RGBA(34, 26, 82, 0.06)
			p.SurfacePressed = ui.RGBA(34, 26, 82, 0.10)
			p.Border = ui.RGBA(34, 26, 82, 0.10)
			p.BorderSubtle = ui.RGBA(34, 26, 82, 0.06)
			p.BorderStrong = ui.RGBA(34, 26, 82, 0.16)
			p.Text = ui.Hex("#1C1838")
			p.TextMuted = ui.Hex("#4F4970")
			p.TextSubtle = ui.Hex("#5F5983")
			p.MultiplierText = ui.Hex("#67618A")
			p.IconMuted = ui.Hex("#4F4970")
			p.Primary = ui.Hex("#6D28D9")
			p.PrimaryFill = ui.Hex("#7C3AED")
			p.PrimaryFg = ui.Hex("#FFFFFF")
			p.PrimaryHover = ui.Hex("#6D28D9")
			p.PrimaryPressed = ui.Hex("#5B21B6")
			p.Accent = ui.Hex("#0E7490")
			p.AccentFill = ui.Hex("#0891B2")
			p.AccentFg = ui.Hex("#FFFFFF")
			p.Accent2 = ui.Hex("#BE185D")
			p.Accent2Fill = ui.Hex("#DB2777")
			p.Warning = ui.Hex("#9A4A06")
			p.WarningFill = ui.Hex("#F59E0B")
			p.Success = ui.Hex("#047857")
			p.Danger = ui.Hex("#BE123C")
			p.Info = ui.Hex("#0E7490")
			p.MessageSurface = ui.RGBA(124, 58, 237, 0.22)
			p.MessageBorder = ui.RGBA(34, 26, 82, 0.11)
			p.CodeBg = ui.RGBA(34, 26, 82, 0.05)
			p.CodeBorder = ui.RGBA(34, 26, 82, 0.10)
			p.TerminalBg = ui.RGBA(250, 249, 255, 0.92)
			p.TerminalFg = ui.Hex("#16203B")
			p.Shadow = ui.RGBA(60, 44, 130, 0.21)
		case "astral":
			p.Canvas, p.Toolbar = ui.Hex("#ffffff"), ui.Hex("#ffffff")
			p.Sidebar, p.Surface = ui.Hex("#f4f5fa"), ui.Hex("#f2f3f8")
			p.SurfaceRaised = ui.Hex("#ffffff")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#e8eaf4"), ui.Hex("#eaedf7"), ui.Hex("#ffffff")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#e9ecf5"), ui.Hex("#dde2f0")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#dfe3f0"), ui.Hex("#eceff7"), ui.Hex("#c6cde2")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#eaedf6"), ui.Hex("#e2e6f2")
			p.MessageSurface, p.MessageBorder = ui.Hex("#f3f4fa"), ui.Hex("#e3e6f2")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#f5f6fb"), ui.Hex("#e3e6f2"), ui.Hex("#f5f6fb")
			p.Accent = ui.Hex("#4f46e5")
			p.Info = ui.Hex("#0891b2")
			p.Primary, p.PrimaryHover, p.PrimaryPressed = ui.Hex("#181924"), ui.Hex("#2a2c3d"), ui.Hex("#0e0f17")
		case "ocean":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f3f6fa"), ui.Hex("#f1f5f9"), ui.Hex("#eff4f9")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#e8eff7"), ui.Hex("#ffffff")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#dce5ef"), ui.Hex("#dee7f1"), ui.Hex("#e7eef6")
			p.Accent = ui.Hex("#0284c7")
		case "grove":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f4f7f5"), ui.Hex("#f2f6f4"), ui.Hex("#eff5f1")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#e8f0eb"), ui.Hex("#ffffff")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#dbe6df"), ui.Hex("#dde8e1"), ui.Hex("#e7efe9")
			p.Accent = ui.Hex("#059669")
		case "ember":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f8f5f2"), ui.Hex("#f6f2ee"), ui.Hex("#f4efe9")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#efe9e3"), ui.Hex("#ffffff")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#e7dfd8"), ui.Hex("#e8e0d9"), ui.Hex("#efe9e3")
			p.Accent = ui.Hex("#c2410c")
		case "iris":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f6f4fa"), ui.Hex("#f4f2f9"), ui.Hex("#f2eff8")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#ece8f6"), ui.Hex("#ffffff")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#e3ddf0"), ui.Hex("#e5dff2"), ui.Hex("#ede9f6")
			p.Accent = ui.Hex("#7c3aed")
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
	if p.Spring && !dark {
		p.RunAccent = ui.Hex("#117A6D")
		p.OkText = ui.Hex("#0F7B5A")
		p.DiffAdd = ui.Hex("#0F7B5A")
		p.DiffDel = ui.Hex("#BC3658")
		p.FailAccent = ui.Hex("#BC3658")
		p.WaitAccent = ui.Hex("#94560A")
		p.HighlightBg = ui.RGBA(36, 179, 162, 0.11)
	} else if p.Spring && dark {
		p.RunAccent = ui.Hex("#4FE2CD")
		p.OkText = ui.Hex("#42D9A8")
		p.DiffAdd = ui.Hex("#42D9A8")
		p.DiffDel = ui.Hex("#F27A97")
		p.FailAccent = ui.Hex("#F27A97")
		p.WaitAccent = ui.Hex("#F2C97D")
		p.HighlightBg = ui.RGBA(79, 226, 205, 0.16)
	} else if dark {
		p.RunAccent = ui.Hex("#60A5FA")
		p.OkText = ui.Hex("#34D399")
		p.DiffAdd = ui.Hex("#34D399")
		p.DiffDel = ui.Hex("#FB7185")
		p.FailAccent = ui.Hex("#F87171")
		p.WaitAccent = ui.Hex("#FBBF24")
		p.HighlightBg = ui.RGBA(96, 165, 250, 0.16)
	} else {
		p.RunAccent = ui.Hex("#2563EB")
		p.OkText = ui.Hex("#047857")
		p.DiffAdd = ui.Hex("#047857")
		p.DiffDel = ui.Hex("#BE123C")
		p.FailAccent = ui.Hex("#BE123C")
		p.WaitAccent = ui.Hex("#9A4A06")
		p.HighlightBg = ui.RGBA(37, 99, 235, 0.10)
	}

	if prefs.HighContrast {
		p.Border = p.Border.Mix(p.Text, 0.40)
		p.BorderSubtle = p.BorderSubtle.Mix(p.Text, 0.30)
		p.TextMuted = p.TextMuted.Mix(p.Text, 0.35)
		p.Focus = p.Text
	}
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
		ct.Added = ui.Hex("#34d399")
		ct.Deleted = ui.Hex("#f87171")
		ct.Modified = p.Accent
	} else {
		ct.Added = ui.Hex("#16a34a")
		ct.Deleted = ui.Hex("#dc2626")
		ct.Modified = p.Accent
	}
	return ct
}

func terminalThemes(preset string, prefs ui.Preferences) (light, dark *terminal.Theme) {
	lp := resolvePalette(preset, false, prefs)
	dp := resolvePalette(preset, true, prefs)
	lt := terminal.LightTheme()
	lt.Background = lp.TerminalBg
	lt.Foreground = lp.TerminalFg
	lt.Cursor = lp.TerminalCursor
	lt.Selection = lp.Accent.Alpha(0.24)
	dt := terminal.DarkTheme()
	dt.Background = dp.TerminalBg
	dt.Foreground = dp.TerminalFg
	dt.Cursor = dp.TerminalCursor
	dt.Selection = dp.Accent.Alpha(0.28)
	return lt, dt
}

var monogramSwatchesDark = [][2]string{
	{"#1e2a45", "#8fb3ff"},
	{"#19302a", "#6ee7b7"},
	{"#2e223d", "#c4b5fd"},
	{"#362519", "#fdba74"},
	{"#192d38", "#7dd3fc"},
	{"#381e2c", "#f9a8d4"},
	{"#2c2d19", "#fde047"},
	{"#1d2e2e", "#5eead4"},
}

var monogramSwatchesLight = [][2]string{
	{"#e0e9ff", "#1d4ed8"},
	{"#dcfce7", "#15803d"},
	{"#ede9fe", "#6d28d9"},
	{"#ffedd5", "#c2410c"},
	{"#e0f2fe", "#0369a1"},
	{"#fce7f3", "#be185d"},
	{"#fef9c3", "#a16207"},
	{"#ccfbf1", "#0f766e"},
}

type projectColorSwatch struct {
	Key        string
	LightBg    string
	LightFg    string
	DarkBg     string
	DarkFg     string
	SwatchDot  string
}

var projectColorSwatches = []projectColorSwatch{
	{Key: "rose", LightBg: "#fee2e2", LightFg: "#dc2626", DarkBg: "#3b1c24", DarkFg: "#fda4af", SwatchDot: "#ef4444"},
	{Key: "blue", LightBg: "#e0e9ff", LightFg: "#1d4ed8", DarkBg: "#1e2a45", DarkFg: "#8fb3ff", SwatchDot: "#3b82f6"},
	{Key: "emerald", LightBg: "#dcfce7", LightFg: "#15803d", DarkBg: "#19302a", DarkFg: "#6ee7b7", SwatchDot: "#10b981"},
	{Key: "violet", LightBg: "#ede9fe", LightFg: "#6d28d9", DarkBg: "#2e223d", DarkFg: "#c4b5fd", SwatchDot: "#8b5cf6"},
	{Key: "orange", LightBg: "#ffedd5", LightFg: "#c2410c", DarkBg: "#362519", DarkFg: "#fdba74", SwatchDot: "#f97316"},
	{Key: "cyan", LightBg: "#e0f2fe", LightFg: "#0369a1", DarkBg: "#192d38", DarkFg: "#7dd3fc", SwatchDot: "#06b6d4"},
	{Key: "amber", LightBg: "#fef9c3", LightFg: "#a16207", DarkBg: "#2c2d19", DarkFg: "#fde047", SwatchDot: "#eab308"},
	{Key: "teal", LightBg: "#ccfbf1", LightFg: "#0f766e", DarkBg: "#1d2e2e", DarkFg: "#5eead4", SwatchDot: "#14b8a6"},
}

func projectSwatchColors(colorKey, fallbackName string, dark bool) (bg, fg, border ui.Color) {
	key := strings.ToLower(strings.TrimSpace(colorKey))
	if key != "" {
		for _, sw := range projectColorSwatches {
			if sw.Key == key {
				if dark {
					bg, fg = ui.Hex(sw.DarkBg), ui.Hex(sw.DarkFg)
				} else {
					bg, fg = ui.Hex(sw.LightBg), ui.Hex(sw.LightFg)
				}
				return bg, fg, fg.Alpha(0.16)
			}
		}
	}
	return monogramStyle(fallbackName, dark)
}

func monogramStyle(name string, dark bool) (bg, fg, border ui.Color) {
	h := fnv.New32a()
	_, _ = h.Write([]byte(strings.ToLower(strings.TrimSpace(name))))
	idx := int(h.Sum32()) % len(monogramSwatchesDark)
	pair := monogramSwatchesDark[idx]
	if !dark {
		pair = monogramSwatchesLight[idx]
	}
	bg, fg = ui.Hex(pair[0]), ui.Hex(pair[1])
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
			From:  ui.Hex("#120E2A"),
			To:    ui.Hex("#0B1528"),
			Angle: 135,
		}, radius)
		// Top-left violet glow (#6D28D9 @ 33%)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.0},
			Radius: max(r.W*0.48, 420),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#6D28D9").Alpha(0.33), At: 0},
				{Color: ui.Hex("#6D28D9").Alpha(0), At: 0.62},
			},
		}, radius)
		// Bottom-right cyan glow (#0891B2 @ 33%)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 1.0, Y: 1.0},
			Radius: max(r.W*0.52, 460),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#0891B2").Alpha(0.33), At: 0},
				{Color: ui.Hex("#0891B2").Alpha(0), At: 0.62},
			},
		}, radius)
		// Upper-center-right magenta glow (#DB2777 @ 20%)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.62, Y: 0.30},
			Radius: max(r.W*0.36, 340),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#DB2777").Alpha(0.20), At: 0},
				{Color: ui.Hex("#DB2777").Alpha(0), At: 0.65},
			},
		}, radius)
		return
	}
	// Light v11-light soft nebula mist
	pt.FillGradient(r, ui.LinearGradient{
		From:  ui.Hex("#F7F4FF"),
		To:    ui.Hex("#EEF5FB"),
		Angle: 135,
	}, radius)
	pt.FillRadialGradient(r, ui.RadialGradient{
		Center: ui.Point{X: 0.08, Y: 0.0},
		Radius: max(r.W*0.48, 420),
		Stops: []ui.GradientStop{
			{Color: ui.Hex("#C4B5FD").Alpha(0.45), At: 0},
			{Color: ui.Hex("#C4B5FD").Alpha(0), At: 0.62},
		},
	}, radius)
	pt.FillRadialGradient(r, ui.RadialGradient{
		Center: ui.Point{X: 1.0, Y: 1.0},
		Radius: max(r.W*0.52, 460),
		Stops: []ui.GradientStop{
			{Color: ui.Hex("#A5F3FC").Alpha(0.45), At: 0},
			{Color: ui.Hex("#A5F3FC").Alpha(0), At: 0.62},
		},
	}, radius)
	pt.FillRadialGradient(r, ui.RadialGradient{
		Center: ui.Point{X: 0.62, Y: 0.30},
		Radius: max(r.W*0.36, 340),
		Stops: []ui.GradientStop{
			{Color: ui.Hex("#FBCFE8").Alpha(0.35), At: 0},
			{Color: ui.Hex("#FBCFE8").Alpha(0), At: 0.65},
		},
	}, radius)
}

// drawThemeBackdropRounded dispatches the atmospheric root/modal backdrop for
// Spring Missive (萤光手信) or Nebula Glass.
func drawThemeBackdropRounded(pt *ui.Painter, r ui.Rect, p palette, radius float32) {
	if p.Spring {
		drawSpringBackdropRounded(pt, r, p.Dark, radius)
		return
	}
	drawNebulaBackdropRounded(pt, r, p.Dark, radius)
}

// drawSpringBackdropRounded paints the Firefly · Spring Missive (萤光手信) daylight
// luminous silk canvas: ivory-pearl wash, crystal-mint morning glow, warm champagne-gold
// bloom, iris-periwinkle & peach-rose bottom horizon, faint 36px stationery plaid grid,
// and the signature 3px top sailor-collar & ribbon trim.
func drawSpringBackdropRounded(pt *ui.Painter, r ui.Rect, dark bool, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if dark {
		pt.FillGradient(r, ui.LinearGradient{
			From:  ui.Hex("#111525"),
			To:    ui.Hex("#171E35"),
			Angle: 145,
		}, radius)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.02},
			Radius: max(r.W*0.44, 380),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#24B3A2").Alpha(0.24), At: 0},
				{Color: ui.Hex("#24B3A2").Alpha(0), At: 0.65},
			},
		}, radius)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.56, Y: 1.04},
			Radius: max(r.W*0.54, 460),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#6F7EE8").Alpha(0.24), At: 0},
				{Color: ui.Hex("#E58BA6").Alpha(0.14), At: 0.42},
				{Color: ui.Hex("#6F7EE8").Alpha(0), At: 0.72},
			},
		}, radius)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.94, Y: 0.06},
			Radius: max(r.W*0.30, 280),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#E5C787").Alpha(0.11), At: 0},
				{Color: ui.Hex("#E5C787").Alpha(0), At: 0.66},
			},
		}, radius)
	} else {
		// L0 Outer Silver-Ash Plaid Tray (#F3F1E9 -> #ECEAE1)
		pt.FillGradient(r, ui.LinearGradient{
			From:  ui.Hex("#F3F1E9"),
			To:    ui.Hex("#ECEAE1"),
			Angle: 145,
		}, radius)
		// Top-left crystal mint light bloom
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.12, Y: 0.02},
			Radius: max(r.W*0.38, 360),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#52DEC9").Alpha(0.16), At: 0},
				{Color: ui.Hex("#52DEC9").Alpha(0), At: 0.65},
			},
		}, radius)
		// Bottom-right Firefly iris-periwinkle & peach-rose starlight halo
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.92, Y: 0.96},
			Radius: max(r.W*0.48, 460),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#6F7EE8").Alpha(0.14), At: 0},
				{Color: ui.Hex("#E48BA4").Alpha(0.09), At: 0.45},
				{Color: ui.Hex("#6F7EE8").Alpha(0), At: 0.74},
			},
		}, radius)

		// Subtle 28px antique-gold stationery plaid weave across the silver-ash tray
		if radius == 0 {
			const step = float32(28)
			lineCol := ui.Hex("#B8904C").Alpha(0.05)
			for x := r.X + step; x < r.X+r.W; x += step {
				pt.Fill(ui.Rect{X: x, Y: r.Y + 3, W: 1, H: r.H - 3}, lineCol, 0)
			}
			for y := r.Y + step; y < r.Y+r.H; y += step {
				pt.Fill(ui.Rect{X: r.X, Y: y, W: r.W, H: 1}, lineCol, 0)
			}
		}
	}

	// Signature 3px top sailor-collar + crystal mint -> champagne gold -> iris ribbon trim
	if radius == 0 {
		ribbon := ui.Rect{X: r.X, Y: r.Y, W: r.W, H: 3}
		pt.FillGradient(ribbon, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#343B47"), At: 0.00},
				{Color: ui.Hex("#343B47"), At: 0.16},
				{Color: ui.Hex("#29B2A1"), At: 0.34},
				{Color: ui.Hex("#6AEAD6"), At: 0.54},
				{Color: ui.Hex("#E2C385"), At: 0.76},
				{Color: ui.Hex("#8C99F4"), At: 0.90},
				{Color: ui.Hex("#E79BB1"), At: 1.00},
			},
		}, 0)
		// Fine sailor-collar ivory pinstripe inside the charcoal band
		pt.Fill(ui.Rect{X: r.X, Y: r.Y + 1, W: r.W * 0.16, H: 0.8}, ui.Hex("#FCFBF7").Alpha(0.72), 0)
	}
}

// drawSpringIslandBg paints the L1 Elevated Floating Ivory Porcelain Stage Island
// (#FCFBF7 with ultra-subtle corner mint & iris-rose atmospheric halos).
func drawSpringIslandBg(pt *ui.Painter, r ui.Rect, dark bool, radius float32) {
	if r.W <= 0 || r.H <= 0 {
		return
	}
	if dark {
		pt.Fill(r, ui.Hex("#161C2E"), radius)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.94, Y: 0.94},
			Radius: max(r.W*0.42, 340),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#6F7EE8").Alpha(0.14), At: 0},
				{Color: ui.Hex("#E48BA4").Alpha(0.08), At: 0.45},
				{Color: ui.Hex("#6F7EE8").Alpha(0), At: 0.72},
			},
		}, radius)
		pt.FillRadialGradient(r, ui.RadialGradient{
			Center: ui.Point{X: 0.08, Y: 0.04},
			Radius: max(r.W*0.36, 280),
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#29B2A1").Alpha(0.12), At: 0},
				{Color: ui.Hex("#29B2A1").Alpha(0), At: 0.65},
			},
		}, radius)
		return
	}
	pt.Fill(r, ui.Hex("#FCFBF7"), radius)
	pt.FillRadialGradient(r, ui.RadialGradient{
		Center: ui.Point{X: 0.94, Y: 0.94},
		Radius: max(r.W*0.42, 360),
		Stops: []ui.GradientStop{
			{Color: ui.Hex("#6F7EE8").Alpha(0.10), At: 0},
			{Color: ui.Hex("#E48BA4").Alpha(0.06), At: 0.44},
			{Color: ui.Hex("#6F7EE8").Alpha(0), At: 0.72},
		},
	}, radius)
	pt.FillRadialGradient(r, ui.RadialGradient{
		Center: ui.Point{X: 0.08, Y: 0.04},
		Radius: max(r.W*0.34, 280),
		Stops: []ui.GradientStop{
			{Color: ui.Hex("#52DEC9").Alpha(0.09), At: 0},
			{Color: ui.Hex("#52DEC9").Alpha(0), At: 0.65},
		},
	}, radius)
}

// ─── Agent Color System (Spec Section 3.2, R-09 ~ R-14) ───

// agentHueSlots defines the 12 evenly spaced hue slots (30° apart) for dynamic agents.
var agentHueSlots = [12]int{10, 40, 70, 100, 130, 160, 190, 220, 250, 280, 310, 340}

type agentColorSpec struct {
	Acc        ui.Color // readable accent text / active highlight (darkened in Light for >=5:1)
	Acc2       ui.Color // brand fill / border color (shared across Dark & Light)
	Tile       ui.Color // icon tile background
	GradFrom   ui.Color // slider & capsule gradient start
	GradTo     ui.Color // slider & capsule gradient end
	LogoMono   ui.Color // tint for monochrome logos (OpenAI: #E8FFF6 dark / #065F46 light)
	RainbowRim bool     // AGY signature 3-stop gradient tile rim
	Hue        int
}

func circularHueDist(a, b int) int {
	d := ((a - b) % 360 + 360) % 360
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
func hslColor(h, s, l float64) ui.Color {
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
	return ui.RGB(r, g, b)
}

func relativeLuminance(c ui.Color) float64 {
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
func contrastRatio(a, b ui.Color) float64 {
	l1 := relativeLuminance(a)
	l2 := relativeLuminance(b)
	if l1 < l2 {
		l1, l2 = l2, l1
	}
	return (l1 + 0.05) / (l2 + 0.05)
}

var lightPanelOpaqueRef = ui.Hex("#F3F2F8")

// solveLightAgentAcc returns HSL(h, 0.70, L) with the maximum L <= 0.50 achieving
// contrast ratio >= 5.0 against the opaque light panel (#F3F2F8).
func solveLightAgentAcc(h float64) ui.Color {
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
				Acc:      ui.Hex("#2DD4A4"),
				Acc2:     ui.Hex("#10A37F"),
				Tile:     ui.Hex("#0E211B"),
				GradFrom: ui.Hex("#10A37F"),
				GradTo:   ui.Hex("#5EEAD4"),
				LogoMono: ui.Hex("#E8FFF6"),
				Hue:      160,
			}
		}
		return agentColorSpec{
			Acc:      ui.Hex("#0A7456"),
			Acc2:     ui.Hex("#10A37F"),
			Tile:     ui.Hex("#E2F5EE"),
			GradFrom: ui.Hex("#0E8F6E"),
			GradTo:   ui.Hex("#22B8A0"),
			LogoMono: ui.Hex("#065F46"),
			Hue:      160,
		}
	case "claude":
		if dark {
			return agentColorSpec{
				Acc:      ui.Hex("#E8875F"),
				Acc2:     ui.Hex("#D97757"),
				Tile:     ui.Hex("#2A1611"),
				GradFrom: ui.Hex("#C2603E"),
				GradTo:   ui.Hex("#F4B183"),
				LogoMono: ui.Hex("#E8875F"),
				Hue:      18,
			}
		}
		return agentColorSpec{
			Acc:      ui.Hex("#A64824"),
			Acc2:     ui.Hex("#D97757"),
			Tile:     ui.Hex("#FBEAE2"),
			GradFrom: ui.Hex("#B5532F"),
			GradTo:   ui.Hex("#E8875F"),
			LogoMono: ui.Hex("#A64824"),
			Hue:      18,
		}
	case "agy":
		if dark {
			return agentColorSpec{
				Acc:        ui.Hex("#7C9BFF"),
				Acc2:       ui.Hex("#4285F4"),
				Tile:       ui.Hex("#111A33"),
				GradFrom:   ui.Hex("#4285F4"),
				GradTo:     ui.Hex("#A78BFA"),
				LogoMono:   ui.Hex("#7C9BFF"),
				RainbowRim: true,
				Hue:        228,
			}
		}
		return agentColorSpec{
			Acc:        ui.Hex("#3A56D4"),
			Acc2:       ui.Hex("#4285F4"),
			Tile:       ui.Hex("#E6EBFD"),
			GradFrom:   ui.Hex("#3B6FE0"),
			GradTo:     ui.Hex("#7C3AED"),
			LogoMono:   ui.Hex("#3A56D4"),
			RainbowRim: true,
			Hue:        228,
		}
	case "opencode":
		if dark {
			return agentColorSpec{
				Acc:      ui.Hex("#ECEAF8"),
				Acc2:     ui.Hex("#B4AED6"),
				Tile:     ui.Hex("#1A1730"),
				GradFrom: ui.Hex("#9B95BE"),
				GradTo:   ui.Hex("#ECEAF8"),
				LogoMono: ui.Hex("#ECEAF8"),
				Hue:      250,
			}
		}
		return agentColorSpec{
			Acc:      ui.Hex("#1C1838"),
			Acc2:     ui.Hex("#4F4970"),
			Tile:     ui.Hex("#ECEAF5"),
			GradFrom: ui.Hex("#4F4970"),
			GradTo:   ui.Hex("#1C1838"),
			LogoMono: ui.Hex("#1C1838"),
			Hue:      250,
		}
	}

	// Dynamic agent: reserve official + preceding registered hues in registry order.
	used := []int{160, 18, 228}
	var brandHue *int
	for _, desc := range domain.RegisteredRuntimes() {
		if desc.ID == "codex" || desc.ID == "claude" || desc.ID == "agy" {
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
