package ui

import (
	"fmt"
	"strings"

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

func (s *desktop) mpCapabilityFilterBar(c *ui.Context, p palette, keyPrefix string, activeFilter *string, showFast bool) {
	type capFilterOpt struct {
		id    string
		label string
		icon  *ui.SVG
	}
	opts := []capFilterOpt{
		{id: "", label: s.tr("All capabilities"), icon: nil},
		{id: "reasoning", label: s.tr("Reasoning"), icon: kubai.Brain()},
		{id: "vision", label: s.tr("Vision"), icon: kubai.Eye()},
		{id: "tools", label: s.tr("Tool calling"), icon: kubai.Wrench()},
		{id: "longctx", label: s.tr("Long context"), icon: kubai.Layers()},
	}
	if showFast {
		opts = append(opts, capFilterOpt{id: "fast", label: s.tr("Fast speed"), icon: kubai.Zap()})
	} else if *activeFilter == "fast" {
		*activeFilter = ""
	}

	ui.Row(c.Key(keyPrefix+"-cap-filters")).Gap(5).Wrap().AlignItems(ui.Center).Children(func() {
		for _, opt := range opts {
			o := opt
			active := *activeFilter == o.id
			btn := ui.ButtonBase(c.Key(keyPrefix+"-cap-"+o.id)).Label(o.label).
				Height(26).Padding(0, 9).Gap(4.5).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			switch {
			case active && p.Nebula:
				btn.Border(1, ui.Transparent).Draw(func(pt *ui.Painter, r ui.Rect) {
					paintLiquidActivePill(pt, r, radiusControl, p, 1)
				})
			case active:
				btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.42))
			case btn.Hovered():
				btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
			default:
				btn.Background(settingsGlassTint(p, 0.42, 0.32)).Border(1, p.BorderSubtle)
			}
			fg := p.TextMuted
			if active {
				fg = p.Accent
			} else if btn.Hovered() {
				fg = p.Text
			}
			btn.Children(func() {
				if o.icon != nil {
					ui.Icon(c, o.icon).FontSize(11.5).TextColor(fg).Shrink(0)
				}
				ui.Text(c, o.label).FontSize(11.5).FontWeight(540).TextColor(fg).SingleLine()
			}).OnClick(func() {
				if active && o.id != "" {
					*activeFilter = ""
				} else {
					*activeFilter = o.id
				}
			})
		}
	})
}

func (s *desktop) mpCapabilityPill(c *ui.Context, p palette, icon *ui.SVG, label, tip, tone string, mono bool) {
	bg, bd, fg := settingsGlassTrackBg(p), p.BorderSubtle, p.TextMuted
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
	pill := ui.Row(c).Height(24).Padding(0, 7).Gap(4).Radius(radiusBadge).AlignItems(ui.Center).Shrink(0).
		Background(bg).Border(1, bd)
	pill.Children(func() {
		if icon != nil {
			ui.Icon(c, icon).FontSize(11).TextColor(fg).Shrink(0)
		}
		t := ui.Text(c, label).FontSize(11).FontWeight(550).TextColor(fg).SingleLine()
		if mono {
			t.Font(p.CodeFont).FontFeatures("tnum")
		}
	})
	if tip != "" {
		overlay.Tooltip(c, pill, tip, overlay.TooltipProps{})
	}
}

// mpCapabilityIconBadge renders a compact icon-only capability tile with subtle semantic
// frosted-glass tinting and reveals the full description in a hover tooltip.
func (s *desktop) mpCapabilityIconBadge(c *ui.Context, p palette, key string, icon *ui.SVG, label, tip, tone string) {
	if icon == nil {
		return
	}
	bg, bd, fg := settingsGlassTint(p, 0.46, 0.34), p.BorderSubtle, p.TextMuted
	switch tone {
	case "primary":
		if p.Mono {
			if p.Dark {
				bg, bd, fg = ui.RGBA(255, 255, 255, 0.08), ui.RGBA(255, 255, 255, 0.16), p.Text
			} else {
				bg, bd, fg = ui.RGBA(28, 32, 40, 0.06), ui.RGBA(28, 32, 40, 0.14), p.Text
			}
		} else if p.Nebula {
			bg, bd, fg = p.Primary.Alpha(0.10), p.Primary.Alpha(0.24), p.Primary
		} else {
			bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.26), p.Accent
		}
	case "accent":
		if p.Mono {
			if p.Dark {
				bg, bd, fg = ui.RGBA(255, 255, 255, 0.07), ui.RGBA(255, 255, 255, 0.14), p.TextMuted
			} else {
				bg, bd, fg = ui.RGBA(28, 32, 40, 0.05), ui.RGBA(28, 32, 40, 0.13), p.TextMuted
			}
		} else {
			bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.24), p.Accent
		}
	case "success":
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.24), p.Success
	case "warning":
		bg, bd, fg = p.WarningSurface, p.Warning.Alpha(0.26), p.Warning
	}

	tile := ui.Box(c.Key(key)).Label(label).
		Size(24, 24).Radius(radiusBadge).Center().Shrink(0).
		Transition(p.Transition)
	if tile.Hovered() {
		hovBg := fg.Alpha(0.15)
		if p.Dark {
			hovBg = fg.Alpha(0.22)
		}
		tile.Background(hovBg).Border(1, fg.Alpha(0.45))
		if !glassIsSolid(p.GlassLevel) {
			tile.Shadow(0, 2, 6, 0, fg.Alpha(0.16))
		}
	} else {
		tile.Background(bg).Border(1, bd)
	}
	tile.Children(func() {
		ui.Icon(c, icon).FontSize(12.5).TextColor(fg).Shrink(0)
	})
	if tip != "" {
		overlay.Tooltip(c, tile, tip, overlay.TooltipProps{})
	}
}

func (s *desktop) mpModelFeatureBadges(c *ui.Context, p palette, caps domain.ModelCapabilities, includeTokens bool) {
	hasFeature := caps.IsGroup || caps.Reasoning || caps.Vision || caps.ToolCalling ||
		caps.HasUltrafast || caps.HasFastTier || caps.NativeProtocol != ""

	ui.Row(c).FillWidth().Gap(5).Wrap().AlignItems(ui.Center).Children(func() {
		if caps.IsGroup {
			lbl := s.tr("Routing group")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Multi-upstream routing group"))
			s.mpCapabilityIconBadge(c, p, "cap-group", kubai.Shuffle(), lbl, tip, "accent")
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
			s.mpCapabilityIconBadge(c, p, "cap-reasoning", kubai.Brain(), lbl, tip, "primary")
		}
		if caps.Vision {
			lbl := s.tr("Vision")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports image & visual input"))
			s.mpCapabilityIconBadge(c, p, "cap-vision", kubai.Eye(), lbl, tip, "accent")
		}
		if caps.ToolCalling {
			lbl := s.tr("Tool calling")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports function & tool calling"))
			s.mpCapabilityIconBadge(c, p, "cap-tools", kubai.Wrench(), lbl, tip, "success")
		}
		if caps.HasUltrafast {
			lbl := s.tr("Ultrafast")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports Standard / Fast / Ultrafast speed tiers"))
			s.mpCapabilityIconBadge(c, p, "cap-speed", kubai.Rocket(), lbl, tip, "warning")
		} else if caps.HasFastTier {
			lbl := s.tr("Fast")
			tip := fmt.Sprintf("%s · %s", lbl, s.tr("Supports Fast priority inference tier"))
			s.mpCapabilityIconBadge(c, p, "cap-speed", kubai.Zap(), lbl, tip, "warning")
		}
		if includeTokens || !hasFeature {
			if caps.ContextWindow > 0 {
				ctxLbl := formatCompactTokenCount(caps.ContextWindow)
				tip := fmt.Sprintf("%s: %s tokens", s.tr("Context window"), formatTokenCountFull(caps.ContextWindow))
				s.mpCapabilityPill(c, p, kubai.Database(), ctxLbl, tip, "neutral", true)
			}
			if caps.MaxOutputTokens > 0 {
				outLbl := formatCompactTokenCount(caps.MaxOutputTokens)
				tip := fmt.Sprintf("%s: %s tokens", s.tr("Max output tokens"), formatTokenCountFull(caps.MaxOutputTokens))
				s.mpCapabilityPill(c, p, kubai.ArrowUp(), outLbl, tip, "neutral", true)
			}
		}
		if caps.NativeProtocol != "" {
			s.mpCapabilityPill(c, p, nil, caps.NativeProtocol, s.tr("Native wire protocol"), "neutral", false)
		}
	})
}

func (s *desktop) mpModelCapabilityBadges(c *ui.Context, p palette, caps domain.ModelCapabilities) {
	s.mpModelFeatureBadges(c, p, caps, true)
}

// mpModelTokenSpecs renders calm inline context-window and max-output specs in the card footer
// so the main capability badge row stays spacious, readable, and single-line.
func (s *desktop) mpModelTokenSpecs(c *ui.Context, p palette, caps domain.ModelCapabilities) {
	if caps.ContextWindow <= 0 && caps.MaxOutputTokens <= 0 {
		return
	}
	ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
		if caps.ContextWindow > 0 {
			ctxLbl := formatCompactTokenCount(caps.ContextWindow)
			tip := fmt.Sprintf("%s: %s tokens", s.tr("Context window"), formatTokenCountFull(caps.ContextWindow))
			item := ui.Row(c).Gap(3.5).AlignItems(ui.Center).Shrink(0)
			item.Children(func() {
				ui.Icon(c, kubai.Database()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
				ui.Text(c, ctxLbl).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
			})
			overlay.Tooltip(c, item, tip, overlay.TooltipProps{})
		}
		if caps.MaxOutputTokens > 0 {
			outLbl := formatCompactTokenCount(caps.MaxOutputTokens)
			tip := fmt.Sprintf("%s: %s tokens", s.tr("Max output tokens"), formatTokenCountFull(caps.MaxOutputTokens))
			item := ui.Row(c).Gap(2.5).AlignItems(ui.Center).Shrink(0)
			item.Children(func() {
				ui.Icon(c, kubai.ArrowUp()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
				ui.Text(c, outLbl).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
			})
			overlay.Tooltip(c, item, tip, overlay.TooltipProps{})
		}
	})
}

// mpBrandTileNamed renders an official brand logo if available, or a deterministic
// colored monogram tile for any arbitrary custom provider without an icon asset.
func (s *desktop) mpBrandTileNamed(c *ui.Context, p palette, brandID, displayName string, size float32, tone string) {
	rad := float32(9)
	if size >= 40 {
		rad = 11
	} else if size <= 26 {
		rad = 7
	}
	if hasBrandLogo(brandID) {
		iconSz := size * 0.56
		bg, bd, fg := settingsGlassTint(p, 0.62, 0.46), p.Border, p.Text
		switch tone {
		case "success":
			bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.28), p.Success
		case "accent":
			bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.30), p.Accent
		}
		ui.Box(c).Size(size, size).Radius(rad).Center().Shrink(0).
			Background(bg).Border(1, bd).Children(func() {
			runtimeLogoTinted(c, brandID, iconSz, fg)
		})
		return
	}
	seed := strings.TrimSpace(displayName)
	if seed == "" {
		seed = strings.TrimSpace(brandID)
	}
	bg, fg, bd := monogramStyle(seed, p.Dark)
	if tone == "success" {
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.30), p.Success
	} else if tone == "accent" {
		bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.32), p.Accent
	}
	fs := size * 0.42
	if fs < 9.5 {
		fs = 9.5
	}
	ui.Box(c).Size(size, size).Radius(rad).Center().Shrink(0).
		Background(bg).Border(1, bd).Children(func() {
		ui.Text(c, monogramLetters(seed)).FontSize(fs).FontWeight(700).TextColor(fg).SingleLine()
	})
}

type mpModelCardOpts struct {
	Key         string
	LogoRuntime string
	LogoModelID string
	Name        string
	ModelID     string
	ProviderTag string
	Caps        domain.ModelCapabilities
	Disabled    bool
	Selected    bool
	FixedHeight float32
	TopRight    func()
	FooterLeft  func()
	FooterRight func()
}

// mpModelCard renders a compact, scannable frosted-glass model card displaying the
// model identity, full capability badges, and footer controls without wasted whitespace.
func (s *desktop) mpModelCard(c *ui.Context, p palette, o mpModelCardOpts) {
	name := strings.TrimSpace(o.Name)
	if name == "" {
		name = o.ModelID
	}

	card := ui.Column(c.Key(o.Key)).Grow(1).Basis(0).MinWidth(0).
		Padding(11, 14, 10, 14).Gap(8).Radius(radiusCard).
		Transition(p.Transition)
	if o.FixedHeight > 0 {
		card.Height(o.FixedHeight)
	}

	switch {
	case o.Selected:
		card.Background(p.AccentSurface.Alpha(0.55)).Border(1.5, p.Accent.Alpha(0.65))
		if p.Nebula {
			card.Shadow(0, 3, 12, 0, p.Accent.Alpha(0.14))
		}
	case card.Hovered():
		card.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
		if !glassIsSolid(p.GlassLevel) {
			card.Shadow(0, 2, 10, 0, settingsGlassCardShadow(p))
		}
	default:
		card.Background(settingsGlassTint(p, 0.56, 0.44)).Border(1, settingsGlassCardBorder(p))
		if !glassIsSolid(p.GlassLevel) {
			card.Shadow(0, 1, 5, 0, settingsGlassCardShadow(p))
		}
	}

	hasFeature := o.Caps.IsGroup || o.Caps.Reasoning || o.Caps.Vision || o.Caps.ToolCalling ||
		o.Caps.HasUltrafast || o.Caps.HasFastTier || o.Caps.NativeProtocol != ""
	showFooterTokens := hasFeature && (o.Caps.ContextWindow > 0 || o.Caps.MaxOutputTokens > 0)

	card.Children(func() {
		// 1. Header: 28x28 icon + comfortable 13.5px Name / 11px ID + Top-right control
		ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Center).Children(func() {
			iconTile := ui.Box(c).Size(28, 28).Radius(radiusControl).Center().Shrink(0).
				Background(settingsGlassTint(p, 0.54, 0.38)).Border(1, p.BorderSubtle)
			if o.Disabled {
				iconTile.Opacity(0.55)
			}
			iconTile.Children(func() {
				modelLogo(c, o.LogoRuntime, o.LogoModelID, 15.5)
			})

			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					nameCol := p.Text
					if o.Disabled {
						nameCol = p.TextSubtle
					}
					ui.Text(c, name).FontSize(13.5).FontWeight(620).TextColor(nameCol).
						SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					if o.ProviderTag != "" {
						s.mpQuietBadge(c, p, o.ProviderTag, false, false)
					}
				})
				ui.Text(c, o.ModelID).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).
					SingleLine().Ellipsis("…")
			})

			if o.TopRight != nil {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(o.TopRight)
			}
		})

		// 2. Compact Icon-Only Capability Badges (descriptions appear on hover tooltip)
		if hasFeature || o.Caps.ContextWindow > 0 || o.Caps.MaxOutputTokens > 0 {
			capWrap := ui.Box(c).FillWidth()
			if o.Disabled {
				capWrap.Opacity(0.55)
			}
			capWrap.Children(func() {
				s.mpModelFeatureBadges(c, p, o.Caps, false)
			})
		}

		// 3. Footer (hairline divider + source/agent scope + calm token specs + actions)
		if o.FooterLeft != nil || o.FooterRight != nil || showFooterTokens {
			ui.Row(c).FillWidth().Padding(8, 0, 0, 0).Gap(8).AlignItems(ui.Center).
				BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
				if o.FooterLeft != nil {
					ui.Row(c).Grow(1).MinWidth(0).Gap(5).AlignItems(ui.Center).Wrap().Children(o.FooterLeft)
				} else {
					ui.Spacer(c)
				}
				if showFooterTokens || o.FooterRight != nil {
					ui.Row(c).Gap(7).AlignItems(ui.Center).Shrink(0).Children(func() {
						if showFooterTokens {
							specWrap := ui.Box(c).Shrink(0)
							if o.Disabled {
								specWrap.Opacity(0.55)
							}
							specWrap.Children(func() {
								s.mpModelTokenSpecs(c, p, o.Caps)
							})
						}
						if o.FooterRight != nil {
							ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(o.FooterRight)
						}
					})
				}
			})
		}
	})
}

// mpModelCardGridPlaceholder balances incomplete last rows in a multi-column card grid.
func mpModelCardGridPlaceholder(c *ui.Context) {
	ui.Box(c).Grow(1).Basis(0).MinWidth(0).Padding(12, 14, 10, 14).Border(1, ui.Transparent)
}

// mpSourceJumpLink renders a quiet clickable source chip inside a model card footer
// that jumps directly to the login account or custom provider where the model originates.
func (s *desktop) mpSourceJumpLink(c *ui.Context, p palette, key, label string, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	if btn.Hovered() {
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.36))
	} else {
		btn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
	}
	fg := p.TextMuted
	if btn.Hovered() {
		fg = p.Accent
	}
	btn.Children(func() {
		ui.Text(c, label).FontSize(11).FontWeight(540).TextColor(fg).SingleLine().Ellipsis("…")
		ui.Icon(c, kubai.ArrowRight()).FontSize(10).TextColor(fg.Alpha(0.75)).Shrink(0)
	}).OnClick(onClick)
}
