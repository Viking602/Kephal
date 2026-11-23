package ui

import (
	_ "embed"
	"strings"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	ailogo "github.com/yldm-tech/ai-logo/mygo"
)

//go:embed brand/akivili-mac-512.png
var akiviliMacDockIconPNG []byte

//go:embed brand/akivili-win-256.png
var akiviliWinAppIconPNG []byte

// Escape Orbit (Direction D) brand marks: monochrome currentColor for small/tinted contexts,
// full-color dark/light marks (with ≤24px optical-weight small variants) for open surfaces,
// and white+amber mark for vivid squircle tiles.
var akivliBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="24" height="24"><g transform="translate(-3.646 -5.992) scale(1.1174)"><path d="M37.46 22.13 A16.5 16.5 0 1 0 39.99 42.74 L44.34 35.79" fill="none" stroke="currentColor" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/><circle cx="26" cy="34" r="6.6" fill="currentColor"/><circle cx="51.65" cy="24.09" r="6.6" fill="currentColor"/></g></svg>`))

var akiviliSmallMarkDark = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><linearGradient id="akg-sm-dark" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#8B5CF6"/><stop offset="1" stop-color="#22D3EE"/></linearGradient></defs><g transform="translate(-3.646 -5.992) scale(1.1174)"><path d="M37.46 22.13 A16.5 16.5 0 1 0 39.99 42.74 L51.65 24.09" fill="none" stroke="url(#akg-sm-dark)" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/><circle cx="26" cy="34" r="6.6" fill="url(#akg-sm-dark)"/><circle cx="51.65" cy="24.09" r="6.6" fill="#FBBF24"/></g></svg>`))

var akiviliSmallMarkLight = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><linearGradient id="akg-sm-light" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#7C3AED"/><stop offset="1" stop-color="#0891B2"/></linearGradient></defs><g transform="translate(-3.646 -5.992) scale(1.1174)"><path d="M37.46 22.13 A16.5 16.5 0 1 0 39.99 42.74 L51.65 24.09" fill="none" stroke="url(#akg-sm-light)" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/><circle cx="26" cy="34" r="6.6" fill="url(#akg-sm-light)"/><circle cx="51.65" cy="24.09" r="6.6" fill="#F59E0B"/></g></svg>`))

var akiviliMarkDark = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><linearGradient id="akg-dark" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#8B5CF6"/><stop offset="1" stop-color="#22D3EE"/></linearGradient></defs><g transform="translate(-2.228 -4.311) scale(1.0680)"><path d="M37.46 22.13 A16.5 16.5 0 1 0 39.99 42.74 L52.18 23.24" fill="none" stroke="url(#akg-dark)" stroke-width="6.4" stroke-linecap="round" stroke-linejoin="round"/><circle cx="26" cy="34" r="6" fill="url(#akg-dark)"/><circle cx="52.18" cy="23.24" r="5.6" fill="#FBBF24"/></g></svg>`))

var akiviliMarkLight = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><linearGradient id="akg-light" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#7C3AED"/><stop offset="1" stop-color="#0891B2"/></linearGradient></defs><g transform="translate(-2.228 -4.311) scale(1.0680)"><path d="M37.46 22.13 A16.5 16.5 0 1 0 39.99 42.74 L52.18 23.24" fill="none" stroke="url(#akg-light)" stroke-width="6.4" stroke-linecap="round" stroke-linejoin="round"/><circle cx="26" cy="34" r="6" fill="url(#akg-light)"/><circle cx="52.18" cy="23.24" r="5.6" fill="#F59E0B"/></g></svg>`))

var akiviliMarkOnVivid = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><g transform="translate(-2.228 -4.311) scale(1.0680)"><path d="M37.46 22.13 A16.5 16.5 0 1 0 39.99 42.74 L46.14 32.91" fill="none" stroke="#FFFFFF" stroke-width="6.4" stroke-linecap="round" stroke-linejoin="round"/><circle cx="26" cy="34" r="6" fill="#FFFFFF"/><circle cx="52.18" cy="23.24" r="5.6" fill="#FBBF24"/></g></svg>`))

// Spring Missive pure-vector 4-point starlight gem mark (no character photo).
var springStarMark = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M12 2.2L14.6 9.4L21.8 12L14.6 14.6L12 21.8L9.4 14.6L2.2 12L9.4 9.4L12 2.2Z" fill="#FFFFFF"/><circle cx="12" cy="12" r="2.2" fill="#24B3A2"/></svg>`))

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
	return lucide.Sparkles()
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
	}
	iconSize := float32(14)
	if o.Size == ltheme.Small {
		iconSize = 13
	} else if o.Size == ltheme.Large {
		iconSize = 16
	}
	b.Children(func() {
		if o.Loading {
			spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(iconSize)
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
	{Key: "folder", Icon: lucide.Folder},
	{Key: "code", Icon: lucide.Code},
	{Key: "terminal", Icon: lucide.Terminal},
	{Key: "rocket", Icon: lucide.Rocket},
	{Key: "globe", Icon: lucide.Globe},
	{Key: "layers", Icon: lucide.Layers},
	{Key: "cpu", Icon: lucide.Cpu},
	{Key: "sparkles", Icon: lucide.Sparkles},
	{Key: "database", Icon: lucide.Database},
	{Key: "box", Icon: lucide.Box},
	{Key: "wrench", Icon: lucide.Wrench},
	{Key: "flame", Icon: lucide.Flame},
}

func projectSymbolSVG(key string) *ui.SVG {
	k := strings.ToLower(strings.TrimSpace(key))
	for _, spec := range projectSymbols {
		if spec.Key == k {
			return spec.Icon()
		}
	}
	return lucide.Folder()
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
			spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(11).TextColor(fg).Shrink(0)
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
