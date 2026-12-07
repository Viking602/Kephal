package ui

import (
	_ "embed"
	"strings"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	ailogo "github.com/yldm-tech/ai-logo/mygo"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

//go:embed brand/kephal-mac-512.png
var kephalMacDockIconPNG []byte

//go:embed brand/kephal-win-256.png
var kephalWinAppIconPNG []byte

// Kephal v6 ("创世涡心") monochrome currentColor mark (Strategy A) for small / monochrome contexts.
var kephalBrandIcon = ui.MustParseSVG([]byte(
	`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50" width="32" height="16">` +
		`<path d="` + kephalV6SmLoopPath + `" fill="currentColor" fill-rule="evenodd"/>` +
		`<path d="` + kephalV6SmStarPath + `" fill="currentColor"/>` +
		`</svg>`,
))

var githubBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z"/></svg>`))

var opencodeBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor" fill-rule="evenodd"><path d="M16 6H8v12h8V6zm4 16H4V2h16v20z"/></svg>`))

var piBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M4.25 5.5C3.56 5.5 3 6.06 3 6.75S3.56 8 4.25 8h2.5v8.25c0 1.24-.56 1.85-1.15 2.15a1.25 1.25 0 0 0 .56 2.37c1.95 0 3.09-1.56 3.09-4.52V8h5.5v8.35c0 2.42 1.32 3.9 3.35 3.9 1.15 0 2.08-.46 2.6-.96a1.25 1.25 0 1 0-1.72-1.81c-.21.2-.48.32-.88.32-.55 0-.85-.41-.85-1.45V8h2.5c.69 0 1.25-.56 1.25-1.25S20.44 5.5 19.75 5.5H4.25z"/></svg>`))

var dimBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M12 2.5 20.5 7.25v9.5L12 21.5l-8.5-4.75v-9.5L12 2.5zm0 2.3L5.5 8.43v7.14L12 19.2l6.5-3.63V8.43L12 4.8zm0 3.2 4 2.25v3.5L12 16l-4-2.25v-3.5L12 8z"/></svg>`))

var magpieBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M21 5.5 16.2 7c-.8-1.4-2.4-2.2-4.1-2-1.8.2-3.3 1.5-3.8 3.3l-5.3 8.9 4.9-2.1 2.5 3.4 2.2-4.4 4.1 1.3c1-.9 1.6-2.3 1.4-3.7l2.9-6.2zm-7.8 2.3a1 1 0 1 1 0 2 1 1 0 0 1 0-2z"/></svg>`))

func aiBrandSlug(id string) string {
	norm := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(id)), "prov:")
	if desc, ok := domain.RuntimeByID(norm); ok && strings.TrimSpace(desc.LogoSlug) != "" {
		return strings.ToLower(strings.TrimSpace(desc.LogoSlug))
	}
	if norm == "magpie" || norm == "magpie-gateway" || strings.HasPrefix(norm, "magpie-") {
		return "magpie"
	}
	if norm == "opencode" || norm == "open code" || strings.HasPrefix(norm, "opencode-") {
		return "opencode"
	}
	if norm == "anthropic-compat" || norm == "custom-anthropic" || strings.HasPrefix(norm, "anthropic-") {
		return "claude"
	}
	if strings.HasPrefix(norm, "deepseek") {
		return "deepseek"
	}
	if norm == "zhipu" || strings.HasPrefix(norm, "zhipu-") || strings.HasPrefix(norm, "glm") {
		return "zhipu"
	}
	if norm == "kimi" || strings.HasPrefix(norm, "kimi-") || strings.HasPrefix(norm, "moonshot") {
		return "kimi"
	}
	if norm == "minimax" || strings.HasPrefix(norm, "minimax-") {
		return "minimax"
	}
	if norm == "qwen" || strings.HasPrefix(norm, "qwen-") || strings.HasPrefix(norm, "dashscope") || strings.HasPrefix(norm, "bailian") {
		return "qwen"
	}
	if norm == "volcengine" || strings.HasPrefix(norm, "volc") || strings.HasPrefix(norm, "doubao") || strings.HasPrefix(norm, "ark") {
		return "volcengine"
	}
	if norm == "groq" || strings.HasPrefix(norm, "groq-") {
		return "groq"
	}
	if norm == "mistral" || strings.HasPrefix(norm, "mistral-") {
		return "mistral"
	}
	if norm == "lmstudio" || strings.HasPrefix(norm, "lmstudio-") || strings.HasPrefix(norm, "lm-studio") {
		return "lmstudio"
	}
	if norm == "vllm" || strings.HasPrefix(norm, "vllm-") {
		return "vllm"
	}
	if norm == "newapi" || norm == "oneapi" || strings.HasPrefix(norm, "newapi-") || strings.HasPrefix(norm, "oneapi-") || strings.HasPrefix(norm, "new-api") || strings.HasPrefix(norm, "one-api") {
		return "newapi"
	}
	if norm == "together" || strings.HasPrefix(norm, "together-") {
		return "together"
	}
	if norm == "fireworks" || strings.HasPrefix(norm, "fireworks-") {
		return "fireworks"
	}
	if norm == "perplexity" || strings.HasPrefix(norm, "perplexity-") {
		return "perplexity"
	}
	if norm == "azure" || strings.HasPrefix(norm, "azure-") {
		return "azure"
	}
	if norm == "bedrock" || strings.HasPrefix(norm, "bedrock-") {
		return "bedrock"
	}
	if norm == "vertex" || norm == "vertexai" || strings.HasPrefix(norm, "vertex-") {
		return "vertexai"
	}
	if norm == "nvidia" || strings.HasPrefix(norm, "nvidia-") {
		return "nvidia"
	}
	if norm == "cohere" || strings.HasPrefix(norm, "cohere-") {
		return "cohere"
	}
	if norm == "cerebras" || strings.HasPrefix(norm, "cerebras-") {
		return "cerebras"
	}
	if norm == "custom-responses" || strings.HasPrefix(norm, "openai-") {
		return "openai"
	}
	if strings.HasPrefix(norm, "openrouter-") {
		return "openrouter"
	}
	if strings.HasPrefix(norm, "siliconflow-") {
		return "siliconcloud"
	}
	if strings.HasPrefix(norm, "ollama-") {
		return "ollama"
	}
	if strings.HasPrefix(norm, "google-") || strings.HasPrefix(norm, "gemini-") {
		return "gemini"
	}
	if strings.HasPrefix(norm, "xai-") || strings.HasPrefix(norm, "grok-") {
		return "grok"
	}
	switch norm {
	case "codex", "openai", "openai-codex", "chatgpt":
		return "openai"
	case "claude", "claude code", "claudecode", "anthropic":
		return "claude"
	case "gemini", "google":
		return "gemini"
	case "xai":
		return "grok"
	case "openrouter":
		return "openrouter"
	case "siliconflow":
		return "siliconcloud"
	case "ollama":
		return "ollama"
	case "agy", "antigravity":
		return "antigravity"
	case "opencode", "open code":
		return "opencode"
	case "pi", "pi-coding-agent":
		return "pi"
	case "dim", "dimcode", "dimagent", "dima":
		return "dim"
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
	svg, _ := brandSVG(slug, true)
	return svg != nil
}

// agentTileBadge renders the signature per-agent square rounded tile (R-12, R-13, R-14):
// distinct tile background + border (rainbow gradient rim for AGY) + official logo or
// 1-2 letter monogram badge when no brand logo exists.
func agentTileBadge(runtimeID string, dark bool, size float32, glow bool) ui.Element {
	spec := agentColors(runtimeID, dark)
	rad := size * 0.30
	iconSz := size * 0.62
	attrs := []s.Attr{
		s.Width(size), s.Height(size),
		s.Radius(rad), s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
	}
	if !spec.RainbowRim {
		attrs = append(attrs, s.Background(spec.Tile), s.BorderWidth(1), s.BorderColor(spec.Acc2.Alpha(0.53)))
	}
	if glow {
		attrs = append(attrs, s.Shadow(s.BoxShadow{Blur: 8, Color: spec.Acc2.Alpha(0.22)}))
	}
	box := ui.Box().Style(attrs...)
	if spec.RainbowRim {
		box.Draw(func(pt *ui.Painter, r ui.Rect) {
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 135,
				Stops: []ui.GradientStop{
					{Color: s.Hex("#4285F4"), At: 0},
					{Color: s.Hex("#A142F4"), At: 0.5},
					{Color: s.Hex("#F4B400"), At: 1},
				},
			}, rad)
			inner := ui.Rect{X: r.X + 1, Y: r.Y + 1, W: max(float32(0), r.W-2), H: max(float32(0), r.H-2)}
			pt.Fill(inner, spec.Tile, max(float32(0), rad-1))
		})
	}
	return box.Children(func() {
		if hasBrandLogo(runtimeID) {
			runtimeLogoTinted(runtimeID, iconSz, spec.LogoMono)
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
		ui.Text(monogramLetters(name)).Style(s.FontSize(fs), s.FontWeight(750), s.TextColor(spec.Acc), s.SingleLine(true))
	})
}

func modelBrandSlug(runtimeID, model string) string {
	m := strings.ToLower(strings.TrimSpace(model))
	prov := ""
	subProv := ""
	if i := strings.IndexByte(m, '/'); i > 0 && i < len(m)-1 {
		prov = m[:i]
		m = m[i+1:]
	}
	leaf := m
	if j := strings.IndexByte(m, '/'); j > 0 && j < len(m)-1 {
		subProv = m[:j]
		leaf = m[j+1:]
	}
	hasProv := func(candidates ...string) bool {
		for _, c := range candidates {
			if prov == c || subProv == c {
				return true
			}
		}
		return false
	}
	switch {
	case strings.Contains(m, "orchestrator"):
		return "antigravity"
	case strings.HasPrefix(leaf, "gpt"), strings.HasPrefix(leaf, "o1"), strings.HasPrefix(leaf, "o3"),
		strings.HasPrefix(leaf, "o4"), strings.Contains(m, "codex"), strings.Contains(m, "chatgpt"),
		hasProv("openai", "openai-codex"):
		return "openai"
	case strings.HasPrefix(leaf, "claude"), leaf == "sonnet", leaf == "opus", leaf == "haiku", leaf == "fable",
		hasProv("anthropic"):
		return "claude"
	case strings.HasPrefix(leaf, "gemini"), hasProv("google", "google-vertex", "google-gemini-cli"):
		return "gemini"
	case strings.Contains(m, "deepseek") || hasProv("deepseek"):
		return "deepseek"
	case strings.Contains(m, "qwen") || hasProv("qwen"):
		return "qwen"
	case strings.Contains(m, "grok") || hasProv("xai"):
		return "grok"
	case strings.Contains(m, "mistral") || strings.Contains(m, "devstral") || hasProv("mistral"):
		return "mistral"
	case strings.Contains(m, "kimi") || hasProv("kimi-coding"):
		return "kimi"
	case strings.Contains(m, "minimax") || hasProv("minimax"):
		return "minimax"
	case strings.Contains(m, "glm") || hasProv("zai", "zhipu"):
		return "zhipu"
	case strings.Contains(m, "doubao") || hasProv("volcengine", "doubao"):
		return "doubao"
	case strings.Contains(m, "llama") || hasProv("meta", "meta-llama"):
		return "meta"
	case strings.Contains(m, "command-") || hasProv("cohere"):
		return "cohere"
	case aiBrandSlug(prov) == "magpie":
		return "magpie"
	case aiBrandSlug(prov) == "opencode":
		return "opencode"
	default:
		return aiBrandSlug(runtimeID)
	}
}

func aiBrandSVG(id string, color bool) *ui.SVG {
	svg, _ := brandSVG(aiBrandSlug(id), color)
	if svg == nil {
		return kubai.Sparkles()
	}
	return svg
}

func brandSVG(slug string, preferColor bool) (svg *ui.SVG, colored bool) {
	switch slug {
	case "pi":
		return piBrandIcon, false
	case "dim":
		return dimBrandIcon, false
	case "magpie":
		return magpieBrandIcon, false
	case "opencode":
		if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
			return svg, false
		}
		return opencodeBrandIcon, false
	}
	if preferColor && slug != "openai" && slug != "kimi" {
		if svg, err := ailogo.Parse(slug, ailogo.Color); err == nil {
			return svg, true
		}
	}
	svg, _ = ailogo.Parse(slug, ailogo.Mono)
	return svg, false
}

func brandMark(slug string, size float32) ui.Element {
	return runtimeLogoTinted(slug, size, s.Palette.TextMuted)
}

func runtimeLogo(runtimeID string, size float32) ui.Element {
	return brandMark(aiBrandSlug(runtimeID), size)
}

func runtimeLogoTinted[C s.ColorValue](runtimeID string, size float32, monoCol C) ui.Element {
	svg, colored := brandSVG(aiBrandSlug(runtimeID), true)
	if colored {
		return ui.Image(svg).Fit(ui.Contain).Style(s.Width(size), s.Height(size), s.NoShrink(true))
	}
	if svg == nil {
		svg = kubai.Sparkles()
	}
	return ui.Icon(svg).Style(s.Width(size), s.Height(size), s.FontSize(size), s.TextColor(monoCol), s.NoShrink(true))
}

func modelLogo(runtimeID, model string, size float32) ui.Element {
	return brandMark(modelBrandSlug(runtimeID, model), size)
}

func runtimeLogoMono[C s.ColorValue](runtimeID string, size float32, color C) ui.Element {
	svg := aiBrandSVG(runtimeID, false)
	return ui.Icon(svg).Style(s.Width(size), s.Height(size), s.TextColor(color), s.NoShrink(true))
}

type btnOpts struct {
	Variant    action.ButtonVariant
	Size       ltheme.Size
	Icon       *ui.SVG
	IconFn     func() *ui.SVG
	EndIcon    *ui.SVG
	Disabled   bool
	DisabledFn func() bool
	Loading    bool
	LoadingFn  func() bool
	Danger     bool
	Tooltip    string
	TooltipFn  func() string
	Hotkey     string
}

var uiButtonTransition = &ui.Transition{
	Animation: ui.Animation{
		Duration: 150 * time.Millisecond,
		Ease:     ui.CubicBezier(0.32, 0.72, 0, 1),
	},
	Colors: true,
}

func lobeBtn[P paletteValue, S ui.StringValue](pal P, key string, label S, o btnOpts) ui.Element {
	c := ui.Current()
	isLoading := func() bool {
		return o.Loading || (o.LoadingFn != nil && o.LoadingFn())
	}
	isDisabled := func() bool {
		return o.Disabled || isLoading() || (o.DisabledFn != nil && o.DisabledFn())
	}
	var b ui.Element
	if o.DisabledFn != nil || o.LoadingFn != nil {
		b = ui.ButtonBase().Key(key).Label(label).Disabled(isDisabled)
	} else {
		b = ui.ButtonBase().Key(key).Label(label).Disabled(o.Disabled || o.Loading)
	}
	b = action.StyleButton(b, "", action.ButtonProps{Variant: o.Variant, Size: o.Size}).Style(
		s.Radius(radiusControl),
		s.Disabled(s.Opacity(0.45), s.Cursor(s.CursorNotAllowed)),
		s.Dynamic(func() s.Attr {
			p := readPalette(pal)
			reduceMotion := p.ReduceMotion || c.Preferences().ReduceMotion
			attrs := make([]s.Attr, 0, 8)
			if o.Danger {
				attrs = append(attrs,
					s.Background(p.DangerSurface),
					s.BorderWidth(1),
					s.BorderColor(p.Danger.Alpha(0.28)),
					s.TextColor(p.Danger),
					s.Hover(s.Background(p.DangerSurface.Mix(p.Danger, 0.12))),
					s.Pressed(s.Background(p.DangerSurface.Mix(p.Danger, 0.22))),
				)
			}
			if !reduceMotion && !p.InstantTransition {
				if p.Transition != nil {
					attrs = append(attrs, ui.Animate(p.Transition))
				}
				if str, ok := any(label).(string); ok && str == "" {
					attrs = append(attrs, s.Pressed(s.Scale(0.965)))
				}
			}
			return s.Of(attrs...)
		}),
	)
	iconSize := float32(14)
	if o.Size == ltheme.Small {
		iconSize = 13
	} else if o.Size == ltheme.Large {
		iconSize = 16
	}
	renderSpinner := func() {
		spinFg := func() s.Color {
			p := readPalette(pal)
			if o.Danger {
				return p.Danger
			}
			if o.Variant == action.Primary {
				return p.PrimaryFg
			}
			return p.Text
		}
		p0 := ui.Untrack(func() palette { return readPalette(pal) })
		rm0 := p0.ReduceMotion || c.Preferences().ReduceMotion
		paintSpinningIcon(key+"-spin", kubai.LoaderCircle(), iconSize, iconSize, spinFg, time.Second, rm0)
	}
	renderIcon := func() {
		if o.IconFn != nil {
			ui.Icon(o.IconFn).Style(s.FontSize(iconSize), s.NoShrink(true))
		} else if o.Icon != nil {
			ui.Icon(o.Icon).Style(s.FontSize(iconSize), s.NoShrink(true))
		}
	}
	b.Children(func() {
		if o.LoadingFn != nil {
			ui.Show(isLoading, renderSpinner, renderIcon)
		} else if o.Loading {
			renderSpinner()
		} else {
			renderIcon()
		}
		if str, ok := any(label).(string); ok {
			if str != "" {
				ui.Text(str).Style(s.SingleLine(true))
			}
		} else {
			ui.Show(func() bool { return readString(label) != "" }, func() {
				ui.Text(label).Style(s.SingleLine(true))
			})
		}
		if o.EndIcon != nil {
			ui.Icon(o.EndIcon).Style(s.FontSize(iconSize), s.NoShrink(true))
		}
	})
	if o.TooltipFn != nil {
		overlay.Tooltip(b, o.TooltipFn, overlay.TooltipProps{Hotkey: o.Hotkey})
	} else if o.Tooltip != "" {
		overlay.Tooltip(b, o.Tooltip, overlay.TooltipProps{Hotkey: o.Hotkey})
	}
	return b
}

func iconActionBtn[P paletteValue, S ui.StringValue, I ui.SVGValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal P, key string, title S, hk string, icon I, active B1, disabled B2, blockSize, glyphSize float32,
) ui.Element {
	b := ui.ButtonBase().Key(key).Label(title).Disabled(disabled).Style(
		s.Width(blockSize), s.Height(blockSize), s.Radius(6),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.BorderWidth(1), s.Cursor(s.CursorPointer),
		s.Disabled(s.Opacity(0.42), s.Cursor(s.CursorNotAllowed)),
		s.Dynamic(func() s.Attr {
			p := readPalette(pal)
			if readBool(active) {
				return s.Of(
					s.Background(p.SurfaceHover),
					s.BorderColor(p.Border),
					s.TextColor(p.Text),
					s.Hover(s.Background(p.SurfaceHover), s.BorderColor(p.BorderStrong), s.TextColor(p.Text)),
					p.TransitionAttr,
				)
			}
			return s.Of(
				s.Background(s.Transparent),
				s.BorderColor(s.Transparent),
				s.TextColor(p.IconMuted),
				s.Hover(s.Background(p.SurfaceHover), s.BorderColor(s.Transparent), s.TextColor(p.Text)),
				s.Pressed(s.Background(p.SurfacePressed), s.BorderColor(s.Transparent), s.TextColor(p.Text)),
				p.TransitionAttr,
			)
		}),
	)
	b.Children(func() {
		ui.Icon(icon).Style(s.FontSize(glyphSize))
	})
	if str, ok := any(title).(string); !ok || str != "" {
		overlay.Tooltip(b, title, overlay.TooltipProps{Hotkey: hk})
	}
	return b
}

func toolbarIconBtn[P paletteValue, S ui.StringValue, I ui.SVGValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal P, key string, title S, hk string, icon I, active B1, disabled B2,
) ui.Element {
	return iconActionBtn(pal, key, title, hk, icon, active, disabled, 28, 15)
}

func sidebarIconBtn[P paletteValue, S ui.StringValue, I ui.SVGValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal P, key string, title S, hk string, icon I, active B1, disabled B2,
) ui.Element {
	return iconActionBtn(pal, key, title, hk, icon, active, disabled, 26, 14.5)
}

func toolbarPill[P paletteValue, S1 ui.StringValue, S2 ui.StringValue, S3 ui.StringValue, B ui.BoolValue](
	pal P, key string, label S1, tip S2, hk string, icon *ui.SVG, badge S3, active B,
) ui.Element {
	b := ui.ButtonBase().Key(key).Label(label).Style(
		s.Height(28), s.Padding(0, 9), s.Gap(6), s.Radius(7),
		s.Align(s.Center), s.NoShrink(true), s.Cursor(s.CursorPointer),
		s.BorderWidth(1),
		s.Dynamic(func() s.Attr {
			p := readPalette(pal)
			if readBool(active) {
				return s.Of(
					s.Background(p.SurfaceHover), s.BorderColor(p.Border), s.TextColor(p.Text),
					p.TransitionAttr,
				)
			}
			return s.Of(
				s.Background(s.Transparent), s.BorderColor(s.Transparent), s.TextColor(p.TextMuted),
				s.Hover(s.Background(p.Surface), s.TextColor(p.Text)),
				p.TransitionAttr,
			)
		}),
	)
	b.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(s.FontSize(14), s.NoShrink(true))
		}
		if str, ok := any(label).(string); ok {
			if str != "" {
				ui.Text(str).Style(s.FontSize(12), s.FontWeight(540), s.SingleLine(true))
			}
		} else {
			ui.Show(func() bool { return readString(label) != "" }, func() {
				ui.Text(label).Style(s.FontSize(12), s.FontWeight(540), s.SingleLine(true))
			})
		}
		if str, ok := any(badge).(string); ok {
			if str != "" {
				ui.Text(str).Style(
					s.FontSize(10), s.FontWeight(620), s.FontFeatures("tnum"),
					s.TextColor(func() s.Color { return readPalette(pal).Accent }),
					s.Padding(1, 5), s.Radius(999),
					s.Background(func() s.Color { return readPalette(pal).AccentSurface }),
					s.SingleLine(true),
				)
			}
		} else {
			ui.Show(func() bool { return readString(badge) != "" }, func() {
				ui.Text(badge).Style(
					s.FontSize(10), s.FontWeight(620), s.FontFeatures("tnum"),
					s.TextColor(func() s.Color { return readPalette(pal).Accent }),
					s.Padding(1, 5), s.Radius(999),
					s.Background(func() s.Color { return readPalette(pal).AccentSurface }),
					s.SingleLine(true),
				)
			})
		}
	})
	if str, ok := any(tip).(string); !ok || str != "" {
		overlay.Tooltip(b, tip, overlay.TooltipProps{Hotkey: hk})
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

func projectBadge[B ui.BoolValue](proj domain.Project, dark B, size float32) ui.Element {
	colorKey := ""
	if proj.Icon != nil {
		colorKey = proj.Icon.Color
	}
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.BorderWidth(1),
		s.Dynamic(func() s.Attr {
			bg, fg, border := projectSwatchColors(colorKey, proj.Name, readBool(dark))
			return s.Of(s.Background(bg), s.BorderColor(border), s.TextColor(fg))
		}),
	).Children(func() {
		if proj.Icon != nil && proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
			iconSz := size * 0.58
			if iconSz < 10 {
				iconSz = 10
			}
			ui.Icon(projectSymbolSVG(proj.Icon.Name)).Style(s.FontSize(iconSz))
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
		ui.Text(text).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func projectBadgeMuted[P paletteValue](proj domain.Project, pal P, size float32) ui.Element {
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.Background(func() s.Color { return readPalette(pal).SidebarControl }),
		s.TextColor(func() s.Color { return readPalette(pal).TextSubtle }),
	).Children(func() {
		if proj.Icon != nil && proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
			iconSz := size * 0.56
			if iconSz < 10 {
				iconSz = 10
			}
			ui.Icon(projectSymbolSVG(proj.Icon.Name)).Style(s.FontSize(iconSz))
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
		ui.Text(text).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func projectMonogram[B ui.BoolValue](name string, dark B, size float32) ui.Element {
	fontSize := size * 0.48
	if fontSize < 9 {
		fontSize = 9
	}
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.BorderWidth(1),
		s.Dynamic(func() s.Attr {
			bg, fg, border := monogramStyle(name, readBool(dark))
			return s.Of(s.Background(bg), s.BorderColor(border), s.TextColor(fg))
		}),
	).Children(func() {
		ui.Text(monogramLetters(name)).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func projectMonogramMuted[P paletteValue](name string, pal P, size float32) ui.Element {
	fontSize := size * 0.46
	if fontSize < 9 {
		fontSize = 9
	}
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.Background(func() s.Color { return readPalette(pal).SidebarControl }),
		s.TextColor(func() s.Color { return readPalette(pal).TextSubtle }),
	).Children(func() {
		ui.Text(monogramLetters(name)).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func statusPill[S ui.StringValue, C1 s.ColorValue, C2 s.ColorValue](text S, fg C1, bg C2, spinning bool) ui.Element {
	reduceMotion := ui.Current().Preferences().ReduceMotion
	return ui.Row().Style(
		s.Align(s.Center), s.Gap(5), s.Padding(2, 8), s.Radius(999), s.NoShrink(true),
		s.Background(bg), s.BorderWidth(1),
		s.BorderColor(func() s.Color { return readColor(fg).Alpha(0.22) }),
	).Children(func() {
		if spinning {
			paintSpinningIcon("", kubai.LoaderCircle(), 11, 11, fg, time.Second, reduceMotion)
		} else {
			ui.Box().Style(s.Width(6), s.Height(6), s.Radius(3), s.Background(fg), s.NoShrink(true))
		}
		ui.Text(text).Style(s.FontSize(11), s.FontWeight(560), s.TextColor(fg), s.SingleLine(true))
	})
}

func fieldLabel[P paletteValue, S ui.StringValue](pal P, text S) ui.Element {
	return ui.Text(text).Style(
		s.FontSize(12), s.FontWeight(560),
		s.TextColor(func() s.Color { return readPalette(pal).TextMuted }),
	)
}
