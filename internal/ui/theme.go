package ui

import (
	"hash/fnv"
	"strings"
	"sync"
	"unicode"

	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

type themePreset struct {
	ID, Name, Swatch string
}

var themePresets = []themePreset{
	{ID: "t3-code", Name: "T3 Code", Swatch: "#6d8dff"},
	{ID: "ocean", Name: "Ocean", Swatch: "#38bdf8"},
	{ID: "grove", Name: "Grove", Swatch: "#34d399"},
	{ID: "ember", Name: "Ember", Swatch: "#f59e0b"},
	{ID: "iris", Name: "Iris", Swatch: "#a78bfa"},
}

type palette struct {
	Dark bool

	Canvas        ui.Color
	Toolbar       ui.Color
	ToolbarBorder ui.Color

	Sidebar            ui.Color
	SidebarBorder      ui.Color
	SidebarControl     ui.Color
	SidebarRowHover    ui.Color
	SidebarRowSelected ui.Color

	Surface        ui.Color
	SurfaceRaised  ui.Color
	SurfaceHover   ui.Color
	SurfacePressed ui.Color

	Border       ui.Color
	BorderSubtle ui.Color
	BorderStrong ui.Color
	Focus        ui.Color

	Text       ui.Color
	TextMuted  ui.Color
	TextSubtle ui.Color
	IconMuted  ui.Color

	Accent        ui.Color
	AccentFg      ui.Color
	AccentSurface ui.Color

	Primary        ui.Color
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
	WarningSurface ui.Color
	Danger         ui.Color
	DangerSurface  ui.Color
	Info           ui.Color
	InfoSurface    ui.Color

	TerminalBg     ui.Color
	TerminalFg     ui.Color
	TerminalCursor ui.Color

	Shadow ui.Color
}

var (
	themeConfigsOnce sync.Once
	themeConfigs     map[string]*ltheme.Config
)

func initThemeConfigs() {
	themeConfigsOnce.Do(func() {
		themeConfigs = make(map[string]*ltheme.Config, len(themePresets))
		for _, preset := range themePresets {
			lp := resolvePalette(preset.ID, false, ui.Preferences{})
			dp := resolvePalette(preset.ID, true, ui.Preferences{})
			themeConfigs[preset.ID] = ltheme.NewConfig(lobeTokensFrom(lp), lobeTokensFrom(dp))
		}
	})
}

func themeConfigFor(preset string) *ltheme.Config {
	initThemeConfigs()
	if cfg, ok := themeConfigs[preset]; ok {
		return cfg
	}
	return themeConfigs["t3-code"]
}

func lobeTokensFrom(p palette) ltheme.Tokens {
	var tk ltheme.Tokens
	if p.Dark {
		tk = *ltheme.Dark()
		tk.BgBase = p.Canvas
		tk.BgLayout = p.Canvas
		tk.BgContainer = p.SurfaceRaised
		tk.BgContainerSecondary = p.Sidebar
		tk.BgElevated = p.SurfaceRaised.Mix(ui.RGB(255, 255, 255), 0.04)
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
		tk.BgContainer = p.SurfaceRaised
		tk.BgContainerSecondary = p.Sidebar
		tk.BgElevated = p.SurfaceRaised
		tk.Border = p.BorderStrong
		tk.BorderSecondary = p.Border
		tk.Split = p.BorderSubtle
		tk.Fill = ui.RGBA(18, 18, 28, 0.12)
		tk.FillSecondary = ui.RGBA(18, 18, 28, 0.075)
		tk.FillTertiary = ui.RGBA(18, 18, 28, 0.045)
		tk.FillQuaternary = ui.RGBA(18, 18, 28, 0.025)
	}
	tk.Dark = p.Dark
	tk.Primary = p.Primary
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
	return ltheme.TokensOf(c), p
}

func resolvePalette(preset string, dark bool, prefs ui.Preferences) palette {
	if preset == "" {
		preset = "t3-code"
	}
	var p palette
	p.Dark = dark
	if dark {
		p = palette{
			Dark:               true,
			Canvas:             ui.Hex("#0c0c0f"),
			Toolbar:            ui.Hex("#0e0e12"),
			ToolbarBorder:      ui.Hex("#1e1e26"),
			Sidebar:            ui.Hex("#111115"),
			SidebarBorder:      ui.Hex("#1f1f27"),
			SidebarControl:     ui.Hex("#18181f"),
			SidebarRowHover:    ui.Hex("#1a1a22"),
			SidebarRowSelected: ui.Hex("#22222c"),
			Surface:            ui.Hex("#15151b"),
			SurfaceRaised:      ui.Hex("#18181f"),
			SurfaceHover:       ui.Hex("#22222b"),
			SurfacePressed:     ui.Hex("#2b2b36"),
			Border:             ui.Hex("#262631"),
			BorderSubtle:       ui.Hex("#1d1d26"),
			BorderStrong:       ui.Hex("#363645"),
			Text:               ui.Hex("#f2f2f5"),
			TextMuted:          ui.Hex("#9090a0"),
			TextSubtle:         ui.Hex("#676777"),
			IconMuted:          ui.Hex("#7a7a8c"),
			Accent:             ui.Hex("#6d8dff"),
			AccentFg:           ui.Hex("#ffffff"),
			Primary:            ui.Hex("#f2f2f5"),
			PrimaryFg:          ui.Hex("#0d0d10"),
			PrimaryHover:       ui.Hex("#e3e3ea"),
			PrimaryPressed:     ui.Hex("#d1d2dc"),
			MessageSurface:     ui.Hex("#1b1b23"),
			MessageBorder:      ui.Hex("#2a2a36"),
			CodeBg:             ui.Hex("#101015"),
			CodeBorder:         ui.Hex("#22222c"),
			Success:            ui.Hex("#34d399"),
			Warning:            ui.Hex("#fbbf24"),
			Danger:             ui.Hex("#f87171"),
			Info:               ui.Hex("#60a5fa"),
			TerminalBg:         ui.Hex("#0a0a0d"),
			TerminalFg:         ui.Hex("#e6e6ed"),
			Shadow:             ui.RGBA(0, 0, 0, 0.45),
		}
		switch preset {
		case "ocean":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#0a0f16"), ui.Hex("#0c121b"), ui.Hex("#0e1520")
			p.Surface, p.SurfaceRaised = ui.Hex("#121b28"), ui.Hex("#152030")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#162131"), ui.Hex("#162233"), ui.Hex("#1c2b40")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#1c2a3e"), ui.Hex("#24354e")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#213046"), ui.Hex("#182436"), ui.Hex("#304664")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#1a273a"), ui.Hex("#1a273a")
			p.MessageSurface, p.MessageBorder = ui.Hex("#162232"), ui.Hex("#253750")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#0b111a"), ui.Hex("#1c2a3e"), ui.Hex("#080c12")
			p.Accent = ui.Hex("#38bdf8")
		case "grove":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#0b100e"), ui.Hex("#0d1310"), ui.Hex("#101613")
			p.Surface, p.SurfaceRaised = ui.Hex("#141c18"), ui.Hex("#17211c")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#18231e"), ui.Hex("#18241e"), ui.Hex("#1f2e27")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#1f2d26"), ui.Hex("#273930")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#23332b"), ui.Hex("#1a2721"), ui.Hex("#32493e")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#1c2922"), ui.Hex("#1c2922")
			p.MessageSurface, p.MessageBorder = ui.Hex("#17221d"), ui.Hex("#263830")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#0c120f"), ui.Hex("#1f2d26"), ui.Hex("#080c0a")
			p.Accent = ui.Hex("#34d399")
		case "ember":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#100e0d"), ui.Hex("#12100f"), ui.Hex("#151211")
			p.Surface, p.SurfaceRaised = ui.Hex("#1b1715"), ui.Hex("#201b19")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#221d1a"), ui.Hex("#211c19"), ui.Hex("#2b2420")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#2a2320"), ui.Hex("#352c28")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#322a26"), ui.Hex("#26201d"), ui.Hex("#473c36")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#28221f"), ui.Hex("#28221f")
			p.MessageSurface, p.MessageBorder = ui.Hex("#211c19"), ui.Hex("#352c28")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#120f0e"), ui.Hex("#2b2420"), ui.Hex("#0d0b0a")
			p.Accent = ui.Hex("#f59e0b")
		case "iris":
			p.Canvas, p.Toolbar, p.Sidebar = ui.Hex("#0d0c13"), ui.Hex("#0f0e16"), ui.Hex("#12101a")
			p.Surface, p.SurfaceRaised = ui.Hex("#171522"), ui.Hex("#1b1828")
			p.SidebarControl, p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#1e1b2c"), ui.Hex("#1e1a2b"), ui.Hex("#272238")
			p.SurfaceHover, p.SurfacePressed = ui.Hex("#252136"), ui.Hex("#302a45")
			p.Border, p.BorderSubtle, p.BorderStrong = ui.Hex("#2c273e"), ui.Hex("#211d30"), ui.Hex("#3f3858")
			p.ToolbarBorder, p.SidebarBorder = ui.Hex("#231f33"), ui.Hex("#231f33")
			p.MessageSurface, p.MessageBorder = ui.Hex("#1d192b"), ui.Hex("#302a44")
			p.CodeBg, p.CodeBorder, p.TerminalBg = ui.Hex("#0f0d16"), ui.Hex("#262236"), ui.Hex("#0a0910")
			p.Accent = ui.Hex("#a78bfa")
		}
	} else {
		p = palette{
			Dark:               false,
			Canvas:             ui.Hex("#f9fafc"),
			Toolbar:            ui.Hex("#f9fafc"),
			ToolbarBorder:      ui.Hex("#e8ecf3"),
			Sidebar:            ui.Hex("#edf1f7"),
			SidebarBorder:      ui.Hex("#e0e5ef"),
			SidebarControl:     ui.Hex("#e5eaf2"),
			SidebarRowHover:    ui.Hex("#e3e9f2"),
			SidebarRowSelected: ui.Hex("#dbe3ef"),
			Surface:            ui.Hex("#f0f3f8"),
			SurfaceRaised:      ui.Hex("#ffffff"),
			SurfaceHover:       ui.Hex("#e7ecf4"),
			SurfacePressed:     ui.Hex("#dce3ee"),
			Border:             ui.Hex("#dfe4ee"),
			BorderSubtle:       ui.Hex("#e8ecf4"),
			BorderStrong:       ui.Hex("#c6cfde"),
			Text:               ui.Hex("#18202c"),
			TextMuted:          ui.Hex("#5e6b7e"),
			TextSubtle:         ui.Hex("#8794a7"),
			IconMuted:          ui.Hex("#6d7a8d"),
			Accent:             ui.Hex("#3b6cf5"),
			AccentFg:           ui.Hex("#ffffff"),
			Primary:            ui.Hex("#36455d"),
			PrimaryFg:          ui.Hex("#ffffff"),
			PrimaryHover:       ui.Hex("#263246"),
			PrimaryPressed:     ui.Hex("#18212f"),
			MessageSurface:     ui.Hex("#eef1f6"),
			MessageBorder:      ui.Hex("#e2e7f0"),
			CodeBg:             ui.Hex("#f4f6fa"),
			CodeBorder:         ui.Hex("#e2e7f0"),
			Success:            ui.Hex("#15803d"),
			Warning:            ui.Hex("#b45309"),
			Danger:             ui.Hex("#dc2626"),
			Info:               ui.Hex("#2563eb"),
			TerminalBg:         ui.Hex("#f5f7fb"),
			TerminalFg:         ui.Hex("#18202c"),
			Shadow:             ui.RGBA(15, 23, 42, 0.08),
		}
		switch preset {
		case "ocean":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f2f6fa"), ui.Hex("#f2f6fa"), ui.Hex("#edf3f9")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#e6eef7"), ui.Hex("#dbe7f4")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#dae4ef"), ui.Hex("#dce6f0"), ui.Hex("#e2ebf4")
			p.Accent = ui.Hex("#0284c7")
		case "grove":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f3f7f5"), ui.Hex("#f3f7f5"), ui.Hex("#edf4f0")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#e6efe9"), ui.Hex("#dae8df")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#d9e5de"), ui.Hex("#dce7e0"), ui.Hex("#e2ece6")
			p.Accent = ui.Hex("#059669")
		case "ember":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f7f4f1"), ui.Hex("#f7f4f1"), ui.Hex("#f3eee9")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#ede7e0"), ui.Hex("#e5dcd3")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#e5ddd5"), ui.Hex("#e7dfd7"), ui.Hex("#ece5de")
			p.Accent = ui.Hex("#c2410c")
		case "iris":
			p.Sidebar, p.Surface, p.MessageSurface = ui.Hex("#f5f3fa"), ui.Hex("#f5f3fa"), ui.Hex("#f0edf8")
			p.SidebarRowHover, p.SidebarRowSelected = ui.Hex("#eae5f6"), ui.Hex("#e1daf2")
			p.Border, p.SidebarBorder, p.ToolbarBorder = ui.Hex("#e2dcf0"), ui.Hex("#e4def1"), ui.Hex("#eae6f4")
			p.Accent = ui.Hex("#7c3aed")
		}
	}

	tintMix := float32(0.14)
	if !dark {
		tintMix = 0.10
	}
	p.AccentSurface = p.Canvas.Mix(p.Accent, tintMix)
	p.SuccessSurface = p.Canvas.Mix(p.Success, tintMix)
	p.WarningSurface = p.Canvas.Mix(p.Warning, tintMix)
	p.DangerSurface = p.Canvas.Mix(p.Danger, tintMix)
	p.InfoSurface = p.Canvas.Mix(p.Info, tintMix)
	p.Focus = p.Accent.Alpha(0.75)
	p.TerminalCursor = p.Accent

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
	if p.Dark {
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
