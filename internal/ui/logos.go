package ui

import (
	_ "embed"
	"strings"
	"time"

	"vortex/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"vortex/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	ailogo "github.com/yldm-tech/ai-logo/mygo"
)

//go:embed brand/vortex-mac-512.png
var vortexMacDockIconPNG []byte

//go:embed brand/vortex-win-256.png
var vortexWinAppIconPNG []byte

// Vortex v6 ("创世涡心") monochrome currentColor mark (Strategy A) for small / monochrome contexts.
var vortexBrandIcon = ui.MustParseSVG([]byte(
	`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50" width="32" height="16">` +
		`<path d="` + vortexV6SmLoopPath + `" fill="currentColor" fill-rule="evenodd"/>` +
		`<path d="` + vortexV6SmStarPath + `" fill="currentColor"/>` +
		`</svg>`,
))

var githubBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z"/></svg>`))

var opencodeBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor" fill-rule="evenodd"><path d="M16 6H8v12h8V6zm4 16H4V2h16v20z"/></svg>`))

func aiBrandSlug(id string) string {
	norm := strings.ToLower(strings.TrimSpace(id))
	if desc, ok := domain.RuntimeByID(norm); ok && strings.TrimSpace(desc.LogoSlug) != "" {
		return strings.ToLower(strings.TrimSpace(desc.LogoSlug))
	}
	switch norm {
	case "codex", "openai", "chatgpt":
		return "openai"
	case "claude", "claude code", "claudecode":
		return "claude"
	case "gemini":
		return "gemini"
	case "agy", "antigravity":
		return "antigravity"
	case "opencode", "open code":
		return "opencode"
	case "chrome":
		return "chrome"
	case "git":
		return "git"
	default:
		return norm
	}
}

func hasBrandLogo(id string) bool {
	slug := aiBrandSlug(id)
	if slug == "" {
		return false
	}
	if slug == "opencode" {
		return true
	}
	if _, err := ailogo.Parse(slug, ailogo.Color); err == nil {
		return true
	}
	if _, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
		return true
	}
	return false
}

// agentTileBadge renders the signature per-agent square rounded tile (R-12, R-13, R-14):
// distinct tile background + border (rainbow gradient rim for AGY) + official logo or
// 1-2 letter monogram badge when no brand logo exists.
func agentTileBadge(c *ui.Context, runtimeID string, dark bool, size float32, glow bool) ui.Element {
	spec := agentColors(runtimeID, dark)
	rad := size * 0.30
	iconSz := size * 0.62
	box := ui.Box(c).Size(size, size).Radius(rad).Center().Shrink(0)
	if spec.RainbowRim {
		box.Draw(func(pt *ui.Painter, r ui.Rect) {
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 135,
				Stops: []ui.GradientStop{
					{Color: ui.Hex("#4285F4"), At: 0},
					{Color: ui.Hex("#A142F4"), At: 0.5},
					{Color: ui.Hex("#F4B400"), At: 1},
				},
			}, rad)
			inner := ui.Rect{X: r.X + 1, Y: r.Y + 1, W: max(float32(0), r.W-2), H: max(float32(0), r.H-2)}
			pt.Fill(inner, spec.Tile, max(float32(0), rad-1))
		})
	} else {
		box.Background(spec.Tile).Border(1, spec.Acc2.Alpha(0.53))
	}
	if glow {
		box.Shadow(0, 0, 8, 0, spec.Acc2.Alpha(0.22))
	}
	return box.Children(func() {
		if hasBrandLogo(runtimeID) {
			runtimeLogoTinted(c, runtimeID, iconSz, spec.LogoMono)
			return
		}
		// Fallback monogram badge when an agent has no logo (R-12)
		name := runtimeName(runtimeID)
		if name == "" {
			name = runtimeID
		}
		fs := size * 0.50
		if fs < 8 {
			fs = 8
		}
		ui.Text(c, monogramLetters(name)).FontSize(fs).FontWeight(750).TextColor(spec.Acc).SingleLine()
	})
}

func modelBrandSlug(runtimeID, model string) string {
	m := strings.ToLower(strings.TrimSpace(model))
	switch {
	case strings.Contains(m, "orchestrator"):
		return "antigravity"
	case strings.HasPrefix(m, "gpt"), strings.HasPrefix(m, "o1"), strings.HasPrefix(m, "o3"),
		strings.HasPrefix(m, "o4"), strings.Contains(m, "codex"), strings.Contains(m, "chatgpt"):
		return "openai"
	case strings.HasPrefix(m, "claude"), m == "sonnet", m == "opus", m == "haiku", m == "fable":
		return "claude"
	case strings.HasPrefix(m, "gemini"):
		return "gemini"
	default:
		return aiBrandSlug(runtimeID)
	}
}

func aiBrandSVG(id string, color bool) *ui.SVG {
	slug := aiBrandSlug(id)
	if slug == "opencode" {
		if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
			return svg
		}
		return opencodeBrandIcon
	}
	variant := ailogo.Mono
	if color && slug != "openai" {
		variant = ailogo.Color
	}
	if svg, err := ailogo.Parse(slug, variant); err == nil {
		return svg
	}
	if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
		return svg
	}
	return kubai.Sparkles()
}

func brandMark(c *ui.Context, slug string, size float32) ui.Element {
	if slug == "openai" || slug == "opencode" {
		return ui.Icon(c, aiBrandSVG(slug, false)).Size(size, size).FontSize(size).Shrink(0)
	}
	svg := aiBrandSVG(slug, true)
	return ui.Image(c, svg).Size(size, size).Fit(ui.Contain).Shrink(0)
}

func runtimeLogo(c *ui.Context, runtimeID string, size float32) ui.Element {
	return brandMark(c, aiBrandSlug(runtimeID), size)
}

func runtimeLogoTinted(c *ui.Context, runtimeID string, size float32, monoCol ui.Color) ui.Element {
	slug := aiBrandSlug(runtimeID)
	if slug == "openai" || slug == "opencode" {
		return ui.Icon(c, aiBrandSVG(slug, false)).Size(size, size).FontSize(size).TextColor(monoCol).Shrink(0)
	}
	return brandMark(c, slug, size)
}

func modelLogo(c *ui.Context, runtimeID, model string, size float32) ui.Element {
	return brandMark(c, modelBrandSlug(runtimeID, model), size)
}

func runtimeLogoMono(c *ui.Context, runtimeID string, size float32, color ui.Color) ui.Element {
	svg := aiBrandSVG(runtimeID, false)
	return ui.Icon(c, svg).Size(size, size).TextColor(color).Shrink(0)
}

type btnOpts struct {
	Variant  action.ButtonVariant
	Size     ltheme.Size
	Icon     *ui.SVG
	EndIcon  *ui.SVG
	Disabled bool
	Loading  bool
	Danger   bool
	Tooltip  string
	Hotkey   string
}

var uiButtonTransition = ui.ElementTransition{
	Duration: 150 * time.Millisecond,
	Ease:     ui.CubicBezier(0.32, 0.72, 0, 1),
	Colors:   true,
}

func lobeBtn(c *ui.Context, p palette, key, label string, o btnOpts) ui.Element {
	disabled := o.Disabled || o.Loading
	b := ui.ButtonBase(c.Key(key)).Label(label).Disabled(disabled)
	b = action.StyleButton(c, b, "", action.ButtonProps{Variant: o.Variant, Size: o.Size})
	if o.Danger {
		bg, border, fg := p.DangerSurface, p.Danger.Alpha(0.28), p.Danger
		if !disabled {
			if b.Pressed() {
				bg = p.DangerSurface.Mix(p.Danger, 0.22)
			} else if b.Hovered() {
				bg = p.DangerSurface.Mix(p.Danger, 0.12)
			}
		}
		b.Background(bg).Border(1, border).TextColor(fg)
	}
	if disabled {
		b.Opacity(0.45).Cursor(ui.CursorNotAllowed)
	} else if !c.Preferences().ReduceMotion {
		b.Transition(p.Transition)
		if b.Pressed() {
			b.Scale(0.965, 0.965)
		}
	}
	iconSize := float32(14)
	if o.Size == ltheme.Small {
		iconSize = 13
	} else if o.Size == ltheme.Large {
		iconSize = 16
	}
	b.Children(func() {
		if o.Loading {
			spin := ui.Icon(c, kubai.LoaderCircle()).FontSize(iconSize)
			spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
		} else if o.Icon != nil {
			ui.Icon(c, o.Icon).FontSize(iconSize).Shrink(0)
		}
		if label != "" {
			ui.Text(c, label).SingleLine()
		}
		if o.EndIcon != nil {
			ui.Icon(c, o.EndIcon).FontSize(iconSize).Shrink(0)
		}
	})
	if o.Tooltip != "" {
		overlay.Tooltip(c, b, o.Tooltip, overlay.TooltipProps{Hotkey: o.Hotkey})
	}
	return b
}

func toolbarIconBtn(c *ui.Context, p palette, key, title, hk string, icon *ui.SVG, active, disabled bool) ui.Element {
	b := action.ActionIcon(c.Key(key), icon, action.ActionIconProps{
		Variant:   action.ActionIconBorderless,
		BlockSize: 28,
		GlyphSize: 15,
		Active:    active,
	}).Disabled(disabled).Label(title)
	if disabled {
		b.Opacity(0.42).Cursor(ui.CursorNotAllowed)
	}
	if active {
		b.Background(p.SurfaceHover).Border(1, p.Border).TextColor(p.Text)
	}
	if title != "" {
		overlay.Tooltip(c, b, title, overlay.TooltipProps{Hotkey: hk})
	}
	return b
}

func sidebarIconBtn(c *ui.Context, p palette, key, title, hk string, icon *ui.SVG, active, disabled bool) ui.Element {
	b := action.ActionIcon(c.Key(key), icon, action.ActionIconProps{
		Variant:   action.ActionIconBorderless,
		BlockSize: 26,
		GlyphSize: 14.5,
		Active:    active,
	}).Disabled(disabled).Label(title)
	if disabled {
		b.Opacity(0.42).Cursor(ui.CursorNotAllowed)
	}
	if active {
		b.Background(p.SurfaceHover).Border(1, p.Border).TextColor(p.Text)
	}
	if title != "" {
		overlay.Tooltip(c, b, title, overlay.TooltipProps{Hotkey: hk})
	}
	return b
}

func toolbarPill(c *ui.Context, p palette, key, label, tip, hk string, icon *ui.SVG, badge string, active bool) ui.Element {
	b := ui.ButtonBase(c.Key(key)).Label(label).
		Height(28).Padding(0, 9).Gap(6).Radius(7).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	fg := p.TextMuted
	if active {
		b.Background(p.SurfaceHover).Border(1, p.Border)
		fg = p.Text
	} else if b.Hovered() {
		b.Background(p.Surface)
		fg = p.Text
	}
	b.Children(func() {
		if icon != nil {
			ui.Icon(c, icon).FontSize(14).TextColor(fg).Shrink(0)
		}
		if label != "" {
			ui.Text(c, label).FontSize(12).FontWeight(540).TextColor(fg).SingleLine()
		}
		if badge != "" {
			ui.Text(c, badge).FontSize(10).FontWeight(620).FontFeatures("tnum").
				TextColor(p.Accent).Padding(1, 5).Radius(999).Background(p.AccentSurface).SingleLine()
		}
	})
	if tip != "" {
		overlay.Tooltip(c, b, tip, overlay.TooltipProps{Hotkey: hk})
	}
	return b
}

type projectSymbolSpec struct {
	Key  string
	Icon func() *ui.SVG
}

var projectSymbols = []projectSymbolSpec{
	{Key: "folder", Icon: kubai.Folder},
	{Key: "code", Icon: kubai.Code},
	{Key: "terminal", Icon: kubai.Terminal},
	{Key: "rocket", Icon: kubai.Rocket},
	{Key: "globe", Icon: kubai.Globe},
	{Key: "layers", Icon: kubai.Layers},
	{Key: "cpu", Icon: kubai.Cpu},
	{Key: "sparkles", Icon: kubai.Sparkles},
	{Key: "database", Icon: kubai.Database},
	{Key: "box", Icon: kubai.Box},
	{Key: "wrench", Icon: kubai.Wrench},
	{Key: "flame", Icon: kubai.Flame},
}

func projectSymbolSVG(key string) *ui.SVG {
	k := strings.ToLower(strings.TrimSpace(key))
	for _, spec := range projectSymbols {
		if spec.Key == k {
			return spec.Icon()
		}
	}
	return kubai.Folder()
}

func projectBadge(c *ui.Context, proj domain.Project, dark bool, size float32) ui.Element {
	colorKey := ""
	if proj.Icon != nil {
		colorKey = proj.Icon.Color
	}
	bg, fg, border := projectSwatchColors(colorKey, proj.Name, dark)
	radius := size * 0.28
	return ui.Box(c).Size(size, size).Radius(radius).Center().Shrink(0).
		Background(bg).Border(1, border).Children(func() {
		if proj.Icon != nil && proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
			iconSz := size * 0.58
			if iconSz < 10 {
				iconSz = 10
			}
			ui.Icon(c, projectSymbolSVG(proj.Icon.Name)).FontSize(iconSz).TextColor(fg)
			return
		}
		text := monogramLetters(proj.Name)
		if proj.Icon != nil && strings.TrimSpace(proj.Icon.Text) != "" {
			text = strings.ToUpper(strings.TrimSpace(proj.Icon.Text))
		}
		fontSize := size * 0.48
		if fontSize < 8.5 {
			fontSize = 8.5
		}
		ui.Text(c, text).FontSize(fontSize).FontWeight(700).TextColor(fg).SingleLine()
	})
}

func projectBadgeMuted(c *ui.Context, proj domain.Project, p palette, size float32) ui.Element {
	radius := size * 0.28
	return ui.Box(c).Size(size, size).Radius(radius).Center().Shrink(0).
		Background(p.SidebarControl).Children(func() {
		if proj.Icon != nil && proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
			iconSz := size * 0.56
			if iconSz < 10 {
				iconSz = 10
			}
			ui.Icon(c, projectSymbolSVG(proj.Icon.Name)).FontSize(iconSz).TextColor(p.TextSubtle)
			return
		}
		text := monogramLetters(proj.Name)
		if proj.Icon != nil && strings.TrimSpace(proj.Icon.Text) != "" {
			text = strings.ToUpper(strings.TrimSpace(proj.Icon.Text))
		}
		fontSize := size * 0.46
		if fontSize < 8.5 {
			fontSize = 8.5
		}
		ui.Text(c, text).FontSize(fontSize).FontWeight(700).TextColor(p.TextSubtle).SingleLine()
	})
}

func projectMonogram(c *ui.Context, name string, dark bool, size float32) ui.Element {
	bg, fg, border := monogramStyle(name, dark)
	fontSize := size * 0.48
	if fontSize < 9 {
		fontSize = 9
	}
	radius := size * 0.28
	return ui.Box(c).Size(size, size).Radius(radius).Center().Shrink(0).
		Background(bg).Border(1, border).Children(func() {
		ui.Text(c, monogramLetters(name)).FontSize(fontSize).FontWeight(700).TextColor(fg).SingleLine()
	})
}

func projectMonogramMuted(c *ui.Context, name string, p palette, size float32) ui.Element {
	fontSize := size * 0.46
	if fontSize < 9 {
		fontSize = 9
	}
	radius := size * 0.28
	return ui.Box(c).Size(size, size).Radius(radius).Center().Shrink(0).
		Background(p.SidebarControl).Children(func() {
		ui.Text(c, monogramLetters(name)).FontSize(fontSize).FontWeight(700).TextColor(p.TextSubtle).SingleLine()
	})
}

func statusPill(c *ui.Context, text string, fg, bg ui.Color, spinning bool) ui.Element {
	return ui.Row(c).AlignItems(ui.Center).Gap(5).Padding(2, 8).Radius(999).Shrink(0).
		Background(bg).Border(1, fg.Alpha(0.22)).Children(func() {
		if spinning {
			spin := ui.Icon(c, kubai.LoaderCircle()).FontSize(11).TextColor(fg).Shrink(0)
			spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
		} else {
			ui.Box(c).Size(6, 6).Radius(3).Background(fg).Shrink(0)
		}
		ui.Text(c, text).FontSize(11).FontWeight(560).TextColor(fg).SingleLine()
	})
}

func fieldLabel(c *ui.Context, p palette, text string) ui.Element {
	return ui.Text(c, text).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
}
