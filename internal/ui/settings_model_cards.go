package ui

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// --- Unified Compact Model Card & Capability Matrix Primitives ---

func formatCompactTokenCount(tokens int64) string {
	if tokens <= 0 {
		return ""
	}
	if tokens >= 1_000_000 {
		if tokens%1_000_000 == 0 {
			return fmt.Sprintf("%dM", tokens/1_000_000)
		}
		return fmt.Sprintf("%.1fM", float64(tokens)/1_000_000.0)
	}
	if tokens >= 1_000 {
		return fmt.Sprintf("%dK", tokens/1_000)
	}
	return fmt.Sprintf("%d", tokens)
}

func formatTokenCountFull(tokens int64) string {
	if tokens <= 0 {
		return ""
	}
	s := fmt.Sprintf("%d", tokens)
	n := len(s)
	if n <= 3 {
		return s
	}
	var b strings.Builder
	rem := n % 3
	if rem > 0 {
		b.WriteString(s[:rem])
	}
	for i := rem; i < n; i += 3 {
		if b.Len() > 0 {
			b.WriteByte(',')
		}
		b.WriteString(s[i : i+3])
	}
	return b.String()
}

func mpCapabilityMatchesFilter(caps domain.ModelCapabilities, filter string) bool {
	switch strings.ToLower(strings.TrimSpace(filter)) {
	case "", "all":
		return true
	case "reasoning":
		return caps.Reasoning
	case "vision":
		return caps.Vision
	case "tools":
		return caps.ToolCalling
	case "longctx":
		return caps.ContextWindow >= 200_000
	case "fast":
		return caps.HasFastTier || caps.HasUltrafast
	default:
		return true
	}
}

func (s *desktop) mpCapabilityFilterBar(_ palette, keyPrefix string, activeFilter *string, showFast bool) {
	rx := s.rxInit()
	s.mpCapabilityFilterBarReactive(keyPrefix, activeFilter, func() bool {
		_ = rx.mpRev.Get()
		return showFast
	})
}

func (s *desktop) mpCapabilityFilterBarReactive(keyPrefix string, activeFilter *string, showFast func() bool) {
	rx := s.rxInit()
	type capFilterOpt struct {
		id       string
		labelKey string
		icon     *ui.SVG
		fastOnly bool
	}
	opts := []capFilterOpt{
		{id: "", labelKey: "All capabilities", icon: nil},
		{id: "reasoning", labelKey: "Reasoning", icon: kubai.Brain()},
		{id: "vision", labelKey: "Vision", icon: kubai.Eye()},
		{id: "tools", labelKey: "Tool calling", icon: kubai.Wrench()},
		{id: "longctx", labelKey: "Long context", icon: kubai.Layers()},
		{id: "fast", labelKey: "Fast speed", icon: kubai.Zap(), fastOnly: true},
	}

	if activeFilter != nil && *activeFilter == "fast" && showFast != nil && !ui.Untrack(showFast) {
		*activeFilter = ""
	}

	ui.Row().Key(keyPrefix+"-cap-filters").Style(style.Gap(5), style.Wrap(true), style.Align(style.Center)).Children(func() {
		renderPill := func(o capFilterOpt) {
			isActive := func() bool {
				_ = rx.mpRev.Get()
				if activeFilter == nil {
					return o.id == ""
				}
				cur := *activeFilter
				if cur == "fast" && showFast != nil && !showFast() {
					cur = ""
				}
				return cur == o.id
			}
			labelFn := s.trSig(o.labelKey)
			btn := ui.ButtonBase().Key(keyPrefix+"-cap-"+o.id).Label(labelFn).Style(
				style.Height(26), style.Padding(0, 9), style.Gap(4.5), style.Radius(radiusControl),
				style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					if isActive() {
						if p.Nebula {
							return style.Of(
								style.Background(style.Transparent),
								style.BorderColor(style.Transparent),
								style.TextColor(p.Accent),
								p.TransitionAttr,
							)
						}
						return style.Of(
							style.Background(p.AccentSurface),
							style.BorderColor(p.Accent.Alpha(0.42)),
							style.TextColor(p.Accent),
							p.TransitionAttr,
						)
					}
					return style.Of(
						style.Background(settingsGlassTint(p, 0.42, 0.32)),
						style.BorderColor(p.BorderSubtle),
						style.TextColor(p.TextMuted),
						style.Hover(
							style.Background(settingsGlassHoverBg(p)),
							style.BorderColor(settingsGlassHoverBorder(p)),
							style.TextColor(p.Text),
						),
						p.TransitionAttr,
					)
				}),
			)
			ui.Effect(func() {
				_ = s.pal()
				_ = isActive()
				btn.Repaint()
			})
			btn.Draw(func(pt *ui.Painter, r ui.Rect) {
				p := s.palPeek()
				if p.Nebula && ui.Untrack(isActive) {
					paintLiquidActivePill(pt, r, radiusControl, p, 1)
				}
			})
			btn.Children(func() {
				if o.icon != nil {
					ui.Icon(o.icon).Style(style.FontSize(11.5), style.NoShrink(true))
				}
				ui.Text(labelFn).Style(style.FontSize(11.5), style.FontWeight(540), style.SingleLine(true))
			}).OnClick(func() {
				if activeFilter == nil {
					return
				}
				if *activeFilter == o.id && o.id != "" {
					*activeFilter = ""
				} else {
					*activeFilter = o.id
				}
				s.bumpMP()
			})
		}

		for _, opt := range opts {
			o := opt
			if o.fastOnly {
				if showFast == nil {
					continue
				}
				ui.Show(showFast, func() {
					renderPill(o)
				})
				continue
			}
			renderPill(o)
		}
	})
}

func mpCapabilityPillTone(p palette, tone string) (bg, bd, fg style.Color) {
	bg, bd, fg = settingsGlassTrackBg(p), p.BorderSubtle, p.TextMuted
	switch tone {
	case "primary":
		if p.Nebula {
			bg, bd, fg = p.Primary.Alpha(0.11), p.Primary.Alpha(0.28), p.Primary
		} else {
			bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.28), p.Accent
		}
	case "accent":
		bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.28), p.Accent
	case "success":
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.26), p.Success
	case "warning":
		bg, bd, fg = p.WarningSurface, p.Warning.Alpha(0.28), p.Warning
	}
	return bg, bd, fg
}

func (s *desktop) mpCapabilityPill(_ palette, icon *ui.SVG, label, tip, tone string, mono bool) {
	pill := ui.Row().Style(
		style.Height(24), style.Padding(0, 7), style.Gap(4), style.Radius(radiusBadge),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, bd, fg := mpCapabilityPillTone(p, tone)
			return style.Of(style.Background(bg), style.BorderColor(bd), style.TextColor(fg))
		}),
	)
	pill.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(style.FontSize(11), style.NoShrink(true))
		}
		if mono {
			ui.Text(label).Style(
				style.FontSize(11), style.FontWeight(550), style.SingleLine(true),
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontFeatures("tnum"),
			)
		} else {
			ui.Text(label).Style(style.FontSize(11), style.FontWeight(550), style.SingleLine(true))
		}
	})
	if tip != "" {
		overlay.Tooltip(pill, tip, overlay.TooltipProps{})
	}
}

func mpCapabilityIconTone(p palette, tone string) (bg, bd, fg style.Color) {
	bg, bd, fg = settingsGlassTint(p, 0.46, 0.34), p.BorderSubtle, p.TextMuted
	switch tone {
	case "primary":
		if p.Mono {
			if p.Dark {
				bg, bd, fg = style.RGBA(255, 255, 255, 0.08), style.RGBA(255, 255, 255, 0.16), p.Text
			} else {
				bg, bd, fg = style.RGBA(28, 32, 40, 0.06), style.RGBA(28, 32, 40, 0.14), p.Text
			}
		} else if p.Nebula {
			bg, bd, fg = p.Primary.Alpha(0.10), p.Primary.Alpha(0.24), p.Primary
		} else {
			bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.26), p.Accent
		}
	case "accent":
		if p.Mono {
			if p.Dark {
				bg, bd, fg = style.RGBA(255, 255, 255, 0.07), style.RGBA(255, 255, 255, 0.14), p.TextMuted
			} else {
				bg, bd, fg = style.RGBA(28, 32, 40, 0.05), style.RGBA(28, 32, 40, 0.13), p.TextMuted
			}
		} else {
			bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.24), p.Accent
		}
	case "success":
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.24), p.Success
	case "warning":
		bg, bd, fg = p.WarningSurface, p.Warning.Alpha(0.26), p.Warning
	}
	return bg, bd, fg
}

// mpCapabilityIconBadge renders a compact icon-only capability tile with subtle semantic
// frosted-glass tinting and reveals the full description in a hover tooltip.
func (s *desktop) mpCapabilityIconBadge(_ palette, key string, icon *ui.SVG, label, tip, tone string) {
	if icon == nil {
		return
	}
	tile := ui.Box().Key(key).Label(label).Style(
		style.Width(24), style.Height(24), style.Radius(radiusBadge),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, bd, fg := mpCapabilityIconTone(p, tone)
			hovBg := fg.Alpha(0.15)
			if p.Dark {
				hovBg = fg.Alpha(0.22)
			}
			hovAttrs := style.Of(style.Background(hovBg), style.BorderColor(fg.Alpha(0.45)))
			if !glassIsSolid(p.GlassLevel) {
				hovAttrs = style.Of(hovAttrs, style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 6, Spread: 0, Color: fg.Alpha(0.16)}))
			}
			return style.Of(
				style.Background(bg),
				style.BorderColor(bd),
				style.TextColor(fg),
				style.Hover(hovAttrs),
				p.TransitionAttr,
			)
		}),
	)
	tile.Children(func() {
		ui.Icon(icon).Style(style.FontSize(12.5), style.NoShrink(true))
	})
	if tip != "" {
		overlay.Tooltip(tile, tip, overlay.TooltipProps{})
	}
}

func (s *desktop) mpModelFeatureBadges(p palette, caps domain.ModelCapabilities, includeTokens bool) {
	hasFeature := caps.IsGroup || caps.Reasoning || caps.Vision || caps.ToolCalling ||
		caps.HasUltrafast || caps.HasFastTier || caps.NativeProtocol != ""

	ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Wrap(true), style.Align(style.Center)).Children(func() {
		if caps.IsGroup {
			lbl := s.tr("Routing group")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Multi-upstream routing group"))
			s.mpCapabilityIconBadge(p, "cap-group", kubai.Shuffle(), lbl, tip, "accent")
		}
		if caps.Reasoning {
			lbl := s.tr("Reasoning")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports extended thinking & reasoning"))
			if len(caps.Efforts) > 0 {
				names := make([]string, 0, len(caps.Efforts))
				for _, e := range caps.Efforts {
					names = append(names, string(e))
				}
				if s.isZH() {
					lbl = fmt.Sprintf("%s · %d档", lbl, len(caps.Efforts))
					tip = fmt.Sprintf("%s（%s）", lbl, strings.Join(names, " / "))
				} else {
					lbl = fmt.Sprintf("%s · %d", lbl, len(caps.Efforts))
					tip = fmt.Sprintf("%s (%s)", lbl, strings.Join(names, " / "))
				}
			}
			s.mpCapabilityIconBadge(p, "cap-reasoning", kubai.Brain(), lbl, tip, "primary")
		}
		if caps.Vision {
			lbl := s.tr("Vision")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports image & visual input"))
			s.mpCapabilityIconBadge(p, "cap-vision", kubai.Eye(), lbl, tip, "accent")
		}
		if caps.ToolCalling {
			lbl := s.tr("Tool calling")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports function & tool calling"))
			s.mpCapabilityIconBadge(p, "cap-tools", kubai.Wrench(), lbl, tip, "success")
		}
		if caps.HasUltrafast {
			lbl := s.tr("Ultrafast")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports Standard / Fast / Ultrafast speed tiers"))
			s.mpCapabilityIconBadge(p, "cap-speed", kubai.Rocket(), lbl, tip, "warning")
		} else if caps.HasFastTier {
			lbl := s.tr("Fast")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports Fast priority inference tier"))
			s.mpCapabilityIconBadge(p, "cap-speed", kubai.Zap(), lbl, tip, "warning")
		}
		if includeTokens || !hasFeature {
			if caps.ContextWindow > 0 {
				ctxLbl := formatCompactTokenCount(caps.ContextWindow)
				tip := fmt.Sprintf("%s: %s tokens", s.tr("Context window"), formatTokenCountFull(caps.ContextWindow))
				s.mpCapabilityPill(p, kubai.Database(), ctxLbl, tip, "neutral", true)
			}
			if caps.MaxOutputTokens > 0 {
				outLbl := formatCompactTokenCount(caps.MaxOutputTokens)
				tip := fmt.Sprintf("%s: %s tokens", s.tr("Max output tokens"), formatTokenCountFull(caps.MaxOutputTokens))
				s.mpCapabilityPill(p, kubai.ArrowUp(), outLbl, tip, "neutral", true)
			}
		}
		if caps.NativeProtocol != "" {
			s.mpCapabilityPill(p, nil, caps.NativeProtocol, s.tr("Native wire protocol"), "neutral", false)
		}
	})
}

func (s *desktop) mpModelCapabilityBadges(p palette, caps domain.ModelCapabilities) {
	s.mpModelFeatureBadges(p, caps, true)
}

// mpModelTokenSpecs renders calm inline context-window and max-output specs in the card footer
// so the main capability badge row stays spacious, readable, and single-line.
func (s *desktop) mpModelTokenSpecs(_ palette, caps domain.ModelCapabilities) {
	if caps.ContextWindow <= 0 && caps.MaxOutputTokens <= 0 {
		return
	}
	subtleCol := s.palColor(func(p palette) style.Color { return p.TextSubtle })
	mutedCol := s.palColor(func(p palette) style.Color { return p.TextMuted })
	codeFont := func() string { return s.pal().CodeFont }

	ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		if caps.ContextWindow > 0 {
			ctxLbl := formatCompactTokenCount(caps.ContextWindow)
			tip := fmt.Sprintf("%s: %s tokens", s.tr("Context window"), formatTokenCountFull(caps.ContextWindow))
			item := ui.Row().Style(style.Gap(3.5), style.Align(style.Center), style.NoShrink(true))
			item.Children(func() {
				ui.Icon(kubai.Database()).Style(style.FontSize(11), style.TextColor(subtleCol), style.NoShrink(true))
				ui.Text(ctxLbl).Style(
					style.Font(codeFont), style.FontFeatures("tnum"),
					style.FontSize(11), style.FontWeight(540), style.TextColor(mutedCol), style.SingleLine(true),
				)
			})
			overlay.Tooltip(item, tip, overlay.TooltipProps{})
		}
		if caps.MaxOutputTokens > 0 {
			outLbl := formatCompactTokenCount(caps.MaxOutputTokens)
			tip := fmt.Sprintf("%s: %s tokens", s.tr("Max output tokens"), formatTokenCountFull(caps.MaxOutputTokens))
			item := ui.Row().Style(style.Gap(2.5), style.Align(style.Center), style.NoShrink(true))
			item.Children(func() {
				ui.Icon(kubai.ArrowUp()).Style(style.FontSize(11), style.TextColor(subtleCol), style.NoShrink(true))
				ui.Text(outLbl).Style(
					style.Font(codeFont), style.FontFeatures("tnum"),
					style.FontSize(11), style.FontWeight(540), style.TextColor(mutedCol), style.SingleLine(true),
				)
			})
			overlay.Tooltip(item, tip, overlay.TooltipProps{})
		}
	})
}

// mpBrandTileNamed renders an official brand logo if available, or a deterministic
// colored monogram tile for any arbitrary custom provider without an icon asset.
func (s *desktop) mpBrandTileNamed(_ palette, brandID, displayName string, size float32, tone string) {
	rad := float32(9)
	if size >= 40 {
		rad = 11
	} else if size <= 26 {
		rad = 7
	}
	if hasBrandLogo(brandID) {
		iconSz := size * 0.56
		tileColors := func(p palette) (bg, bd, fg style.Color) {
			bg, bd, fg = settingsGlassTint(p, 0.62, 0.46), p.Border, p.Text
			switch tone {
			case "success":
				bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.28), p.Success
			case "accent":
				bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.30), p.Accent
			}
			return bg, bd, fg
		}
		ui.Box().Style(
			style.Width(size), style.Height(size), style.Radius(rad),
			style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
			style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				bg, bd, _ := tileColors(p)
				return style.Of(style.Background(bg), style.BorderColor(bd))
			}),
		).Children(func() {
			runtimeLogoTinted(brandID, iconSz, func() style.Color {
				_, _, fg := tileColors(s.pal())
				return fg
			})
		})
		return
	}
	seed := strings.TrimSpace(displayName)
	if seed == "" {
		seed = strings.TrimSpace(brandID)
	}
	monoColors := func(p palette) (bg, bd, fg style.Color) {
		bg, fg, bd = monogramStyle(seed, p.Dark)
		if tone == "success" {
			bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.30), p.Success
		} else if tone == "accent" {
			bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.32), p.Accent
		}
		return bg, bd, fg
	}
	fs := size * 0.42
	if fs < 9.5 {
		fs = 9.5
	}
	ui.Box().Style(
		style.Width(size), style.Height(size), style.Radius(rad),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, bd, fg := monoColors(p)
			return style.Of(style.Background(bg), style.BorderColor(bd), style.TextColor(fg))
		}),
	).Children(func() {
		ui.Text(monogramLetters(seed)).Style(style.FontSize(fs), style.FontWeight(700), style.SingleLine(true))
	})
}

type mpModelCardOpts struct {
	Key         string
	LogoRuntime string
	LogoModelID string
	Name        string
	NameFn      func() string
	ModelID     string
	ProviderTag string
	Caps        domain.ModelCapabilities
	CapsFn      func() domain.ModelCapabilities
	Disabled    bool
	DisabledFn  func() bool
	Selected    bool
	SelectedFn  func() bool
	FixedHeight float32
	TopRight    func()
	FooterLeft  func()
	FooterRight func()
}

func mpCapsHasFeature(caps domain.ModelCapabilities) bool {
	return caps.IsGroup || caps.Reasoning || caps.Vision || caps.ToolCalling ||
		caps.HasUltrafast || caps.HasFastTier || caps.NativeProtocol != ""
}

// mpModelCard renders a compact, scannable frosted-glass model card displaying the
// model identity, full capability badges, and footer controls without wasted whitespace.
func (s *desktop) mpModelCard(_ palette, o mpModelCardOpts) {
	rx := s.rxInit()
	isDisabled := func() bool {
		if o.DisabledFn != nil {
			return o.DisabledFn()
		}
		return o.Disabled
	}
	isSelected := func() bool {
		if o.SelectedFn != nil {
			return o.SelectedFn()
		}
		return o.Selected
	}
	resolveName := func() string {
		n := o.Name
		if o.NameFn != nil {
			n = o.NameFn()
		}
		n = strings.TrimSpace(n)
		if n == "" {
			return o.ModelID
		}
		return n
	}
	resolveCaps := func() domain.ModelCapabilities {
		if o.CapsFn != nil {
			return o.CapsFn()
		}
		return o.Caps
	}
	dimAttr := func() style.Attr {
		if o.DisabledFn != nil {
			return ui.LiveOpacity(func() float32 {
				if o.DisabledFn() {
					return 0.55
				}
				return 1
			})
		}
		if o.Disabled {
			return style.Opacity(0.55)
		}
		return style.Attr{}
	}

	cardAttrs := []style.Attr{
		style.Grow(1), style.Basis(0), style.MinWidth(0),
		style.Padding(11, 14, 10, 14), style.Gap(8), style.Radius(radiusCard),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			if isSelected() {
				attrs := []style.Attr{
					style.Background(p.AccentSurface.Alpha(0.55)),
					style.BorderWidth(1.5),
					style.BorderColor(p.Accent.Alpha(0.65)),
					p.TransitionAttr,
				}
				if p.Nebula {
					attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 3, Blur: 12, Spread: 0, Color: p.Accent.Alpha(0.14)}))
				}
				return style.Of(attrs...)
			}
			hovAttrs := []style.Attr{
				style.Background(settingsGlassControlBg(p, true)),
				style.BorderColor(p.BorderStrong),
			}
			baseAttrs := []style.Attr{
				style.Background(settingsGlassTint(p, 0.56, 0.44)),
				style.BorderWidth(1),
				style.BorderColor(settingsGlassCardBorder(p)),
				p.TransitionAttr,
			}
			if !glassIsSolid(p.GlassLevel) {
				baseAttrs = append(baseAttrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 5, Spread: 0, Color: settingsGlassCardShadow(p)}))
				hovAttrs = append(hovAttrs, style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}))
			}
			baseAttrs = append(baseAttrs, style.Hover(hovAttrs...))
			return style.Of(baseAttrs...)
		}),
	}
	if o.FixedHeight > 0 {
		cardAttrs = append(cardAttrs, style.Height(o.FixedHeight))
	}

	card := ui.Column().Key(o.Key).Style(cardAttrs...)
	card.Children(func() {
		// 1. Header: 28x28 icon + comfortable 13.5px Name / 11px ID + Top-right control
		ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Center)).Children(func() {
			iconTile := ui.Box().Style(
				style.Width(28), style.Height(28), style.Radius(radiusControl),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.Background(settingsGlassTint(p, 0.54, 0.38)),
						style.BorderColor(p.BorderSubtle),
					)
				}),
				dimAttr(),
			)
			iconTile.Children(func() {
				modelLogo(o.LogoRuntime, o.LogoModelID, 15.5)
			})

			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
					nameColor := func() style.Color {
						p := s.pal()
						if isDisabled() {
							return p.TextSubtle
						}
						return p.Text
					}
					if o.NameFn != nil {
						ui.Text(resolveName).Style(
							style.FontSize(13.5), style.FontWeight(620),
							style.TextColor(nameColor), style.SingleLine(true), style.Ellipsis("…"),
							style.Grow(1), style.MinWidth(0),
						)
					} else {
						ui.Text(resolveName()).Style(
							style.FontSize(13.5), style.FontWeight(620),
							style.TextColor(nameColor), style.SingleLine(true), style.Ellipsis("…"),
							style.Grow(1), style.MinWidth(0),
						)
					}
					if o.ProviderTag != "" {
						s.mpQuietBadge(s.palPeek(), o.ProviderTag, false, false)
					}
				})
				ui.Text(o.ModelID).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true), style.Ellipsis("…"),
				)
			})

			if o.TopRight != nil {
				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(o.TopRight)
			}
		})

		// 2. Compact Icon-Only Capability Badges (descriptions appear on hover tooltip)
		if o.CapsFn != nil {
			ui.Dynamic(func() {
				_ = rx.language.Get()
				caps := resolveCaps()
				if !mpCapsHasFeature(caps) && caps.ContextWindow <= 0 && caps.MaxOutputTokens <= 0 {
					return
				}
				ui.Box().Style(style.Width(style.Fill), dimAttr()).Children(func() {
					s.mpModelFeatureBadges(s.palPeek(), caps, false)
				})
			})
		} else {
			caps := o.Caps
			if mpCapsHasFeature(caps) || caps.ContextWindow > 0 || caps.MaxOutputTokens > 0 {
				ui.Box().Style(style.Width(style.Fill), dimAttr()).Children(func() {
					s.mpModelFeatureBadges(s.palPeek(), caps, false)
				})
			}
		}

		// 3. Footer (hairline divider + source/agent scope + calm token specs + actions)
		hasFooter := func() bool {
			if o.FooterLeft != nil || o.FooterRight != nil {
				return true
			}
			caps := resolveCaps()
			return mpCapsHasFeature(caps) && (caps.ContextWindow > 0 || caps.MaxOutputTokens > 0)
		}
		renderFooter := func() {
			ui.Row().Style(
				style.Width(style.Fill), style.Padding(8, 0, 0, 0), style.Gap(8), style.Align(style.Center),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.BorderWidth(1, 0, 0, 0),
			).Children(func() {
				if o.FooterLeft != nil {
					ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(5), style.Align(style.Center), style.Wrap(true)).Children(o.FooterLeft)
				} else {
					ui.Spacer()
				}
				ui.Row().Style(style.Gap(7), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					if o.CapsFn != nil {
						ui.Dynamic(func() {
							_ = rx.language.Get()
							caps := resolveCaps()
							if mpCapsHasFeature(caps) && (caps.ContextWindow > 0 || caps.MaxOutputTokens > 0) {
								ui.Box().Style(style.NoShrink(true), dimAttr()).Children(func() {
									s.mpModelTokenSpecs(s.palPeek(), caps)
								})
							}
						})
					} else {
						caps := o.Caps
						if mpCapsHasFeature(caps) && (caps.ContextWindow > 0 || caps.MaxOutputTokens > 0) {
							ui.Box().Style(style.NoShrink(true), dimAttr()).Children(func() {
								s.mpModelTokenSpecs(s.palPeek(), caps)
							})
						}
					}
					if o.FooterRight != nil {
						ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(o.FooterRight)
					}
				})
			})
		}

		if o.CapsFn != nil && o.FooterLeft == nil && o.FooterRight == nil {
			ui.Show(hasFooter, renderFooter)
		} else if hasFooter() {
			renderFooter()
		}
	})
}

// mpModelCardGridPlaceholder balances incomplete last rows in a multi-column card grid.
func mpModelCardGridPlaceholder() {
	ui.Box().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Padding(12, 14, 10, 14), style.BorderWidth(1), style.BorderColor(style.Transparent))
}

// mpSourceJumpLink renders a quiet clickable source chip inside a model card footer
// that jumps directly to the login account or custom provider where the model originates.
func (s *desktop) mpSourceJumpLink(_ palette, key, label string, onClick func()) {
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Height(22), style.Padding(0, 7), style.Gap(4), style.Radius(6),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.Background(settingsGlassTint(p, 0.44, 0.34)),
				style.BorderColor(p.BorderSubtle),
				style.TextColor(p.TextMuted),
				style.Hover(
					style.Background(p.AccentSurface),
					style.BorderColor(p.Accent.Alpha(0.36)),
					style.TextColor(p.Accent),
				),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		ui.Text(label).Style(style.FontSize(11), style.FontWeight(540), style.SingleLine(true), style.Ellipsis("…"))
		ui.Icon(kubai.ArrowRight()).Style(style.FontSize(10), style.Opacity(0.75), style.NoShrink(true))
	}).OnClick(onClick)
}
