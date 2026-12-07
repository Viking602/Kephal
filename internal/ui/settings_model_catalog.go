package ui

import (
	"fmt"
	"slices"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

// --- Authoritative Official Account Login & Native Model Resolution ---

func (s *desktop) resolvedExclusiveLoginAccount(rtID string) *agent.AccountInfo {
	if s.probes == nil {
		return nil
	}
	acc := s.probes[rtID].Account
	if !acc.IsOfficialOAuth() {
		return nil
	}
	return acc
}

// isLoginAccountConnected reports whether rtID has an active official CLI OAuth login
// (ChatGPT OAuth for Codex, Anthropic OAuth for Claude Code, Google OAuth for AGY,
// Dim OAuth for DimAgent). Unlogged-in CLIs as well as custom-endpoint, API-key, or
// Auth-Token overrides strictly return false so neither Settings nor the Model Picker
// show non-OAuth CLI models.
func (s *desktop) isLoginAccountConnected(rtID string) bool {
	switch strings.ToLower(strings.TrimSpace(rtID)) {
	case "codex":
		return s.resolvedCodexHostAccount().IsOfficialOAuth()
	case "claude", "agy", "dim":
		return s.resolvedExclusiveLoginAccount(rtID) != nil
	default:
		return false
	}
}

func (s *desktop) isBridgedCodexModel(rtID string, m domain.ModelInfo) bool {
	if !domain.RuntimeSupportsCodexSync(rtID) {
		return false
	}
	if strings.TrimSpace(m.CustomProviderID) != "" {
		return false
	}
	lowID := strings.ToLower(strings.TrimSpace(m.ID))
	if strings.HasPrefix(lowID, "openai-codex/") {
		return true
	}
	if strings.HasPrefix(lowID, "openai/") {
		lowDesc := strings.ToLower(strings.TrimSpace(m.Description))
		if strings.HasPrefix(lowDesc, "codex") {
			return true
		}
		if s.settingsDraft.IsCodexPiBridgeEnabled() && s.isLoginAccountConnected("codex") {
			slug := strings.TrimPrefix(lowID, "openai/")
			for _, cm := range s.detectedNativeCodexModels() {
				if strings.EqualFold(strings.TrimSpace(cm.ID), slug) {
					return true
				}
			}
		}
	}
	return false
}

func (s *desktop) isBridgedCodexModelInPi(m domain.ModelInfo) bool {
	return s.isBridgedCodexModel("pi", m)
}

// detectedExclusiveLoginModels returns only native/OAuth models belonging to rtID
// when that CLI account is genuinely logged in (never leaking custom or Codex-bridged models).
func (s *desktop) detectedExclusiveLoginModels(rtID string) []domain.ModelInfo {
	rtID = strings.ToLower(strings.TrimSpace(rtID))
	if rtID != "pi" && !s.isLoginAccountConnected(rtID) {
		return nil
	}
	raw := s.runtimeModels(rtID)
	if len(raw) == 0 {
		return nil
	}
	out := make([]domain.ModelInfo, 0, len(raw))
	for _, m := range raw {
		if strings.TrimSpace(m.CustomProviderID) != "" {
			continue
		}
		if s.isBridgedCodexModel(rtID, m) {
			continue
		}
		out = append(out, m)
	}
	return out
}

// selectableRuntimeModels returns runtime models eligible for selection, omitting
// native CLI models when rt requires an official OAuth account and only has a
// custom endpoint, API key, auth token, or signed-out state.
func (s *desktop) selectableRuntimeModels(rt string) []domain.ModelInfo {
	raw := s.runtimeModels(rt)
	if len(raw) == 0 {
		return nil
	}
	low := strings.ToLower(strings.TrimSpace(rt))
	switch low {
	case "codex", "claude", "agy", "dim":
		if s.isLoginAccountConnected(low) {
			return raw
		}
		out := make([]domain.ModelInfo, 0, len(raw))
		for _, m := range raw {
			if strings.TrimSpace(m.CustomProviderID) != "" {
				out = append(out, m)
				continue
			}
			if s.isBridgedCodexModel(low, m) && s.isLoginAccountConnected("codex") {
				out = append(out, m)
			}
		}
		return out
	default:
		return raw
	}
}

func (s *desktop) findDraftOrSavedProvider(id string) (domain.CustomModelProvider, bool) {
	id = strings.TrimSpace(id)
	if id == "" {
		return domain.CustomModelProvider{}, false
	}
	for _, p := range s.settingsDraft.ModelProviders {
		if strings.EqualFold(strings.TrimSpace(p.ID), id) {
			return p, true
		}
	}
	for _, p := range s.runtimeSettings.ModelProviders {
		if strings.EqualFold(strings.TrimSpace(p.ID), id) {
			return p, true
		}
	}
	return domain.CustomModelProvider{}, false
}

func (s *desktop) loginProviderDisplayName(rtID string) string {
	switch strings.ToLower(strings.TrimSpace(rtID)) {
	case "codex":
		return "OpenAI (Codex)"
	case "claude":
		return "Claude Code"
	case "agy":
		return "AGY"
	case "dim":
		return "DimAgent"
	default:
		return runtimeName(rtID)
	}
}

func (s *desktop) loginProviderAuthBadge(rtID string) string {
	switch strings.ToLower(strings.TrimSpace(rtID)) {
	case "claude", "dim":
		return "OAuth"
	case "agy":
		return s.tr("Google Login")
	default:
		return ""
	}
}

type mpNativeCardRow struct {
	key      string
	isHeader bool
	rowIdx   int
	cols     int
	count    int
	id0      string
	id1      string
	rev      uint64
	lang     string
	bridgeOn bool
	loggedIn bool
}

// --- Subscription / OAuth Login Provider Detail View (Claude Code / AGY / DimAgent) ---

func (s *desktop) settingsExclusiveLoginProviderDetail(_ palette, rtID string, narrow bool) {
	rx := s.rxInit()
	rtID = strings.ToLower(strings.TrimSpace(rtID))
	desc, ok := domain.RuntimeByID(rtID)
	if !ok {
		desc = domain.RuntimeDescriptor{ID: rtID, Name: runtimeName(rtID), Short: runtimeShortName(rtID)}
	}
	title := s.loginProviderDisplayName(rtID)

	signInHintFn := func() string {
		switch rtID {
		case "claude":
			return s.tr("Sign in with Claude Code (`claude login`) to load OAuth subscription models.")
		case "agy":
			return s.tr("Sign in with AGY (`agy`) to load Google account models.")
		case "dim":
			return s.tr("Sign in with DimAgent OAuth to load Dim native models.")
		default:
			return fmt.Sprintf(s.tr("Sign in with %s to load native account models."), desc.Name)
		}
	}
	scopeNoteFn := func() string {
		switch rtID {
		case "claude":
			return s.tr("OAuth login models apply only within Claude Code sessions.")
		case "agy":
			return s.tr("Google login models apply only within AGY sessions.")
		case "dim":
			return s.tr("OAuth login models apply only within DimAgent sessions.")
		default:
			return fmt.Sprintf(s.tr("Native account models apply only within %s sessions."), desc.Name)
		}
	}

	computeModels := func() (nativeModels, visible []domain.ModelInfo, hasSpeed bool, q string) {
		_ = rx.probesRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.mpRev.Get()
		nativeModels = s.detectedExclusiveLoginModels(rtID)
		q = strings.ToLower(strings.TrimSpace(s.mp.loginModelQuery))
		visible = make([]domain.ModelInfo, 0, len(nativeModels))
		for _, m := range nativeModels {
			caps := m.ResolveCapabilities(rtID)
			if caps.HasFastTier || caps.HasUltrafast {
				hasSpeed = true
			}
			if q != "" && !modelCatalogMatches(q, m.Name, m.ID, m.Description) {
				continue
			}
			if !mpCapabilityMatchesFilter(caps, s.mp.loginCapFilter) {
				continue
			}
			visible = append(visible, m)
		}
		return nativeModels, visible, hasSpeed, q
	}

	loginSearchSig := s.mpBoundStringSignal(
		func() string { return s.mp.loginModelQuery },
		func(v string) { s.mp.loginModelQuery = v },
	)

	renderLoginHeader := func() {
		ui.Column().Style(style.Width(style.Fill), style.Gap(10), style.Padding(0, 0, 10, 0)).Children(func() {
			// 1. Clean Cindy-style Subscription / Login Provider Hero Card
			ui.Column().Key("mp-login-hero-"+rtID).Style(
				style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.BorderColor(settingsGlassCardBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
					)
				}),
			).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
				ui.Dynamic(func() {
					_ = rx.probesRev.Get()
					_ = rx.settingsRev.Get()
					_ = rx.mpRev.Get()
					_ = rx.language.Get()
					acc := s.resolvedExclusiveLoginAccount(rtID)
					loggedIn := s.isLoginAccountConnected(rtID)
					authBadge := s.loginProviderAuthBadge(rtID)
					signInHint := signInHintFn()

					ui.Row().Style(style.Width(style.Fill), style.Padding(12, 15), style.Gap(12), style.Align(style.Center), style.Wrap(true)).Children(func() {
						tone := ""
						if loggedIn {
							tone = "success"
						}
						s.mpBrandTileNamed(s.palPeek(), rtID, title, 36, tone)

						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
							ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
								ui.Text(title).Style(
									style.FontSize(15), style.FontWeight(660),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								)
								if authBadge != "" {
									s.mpQuietBadge(s.palPeek(), authBadge, false, false)
								}
								if acc != nil && strings.TrimSpace(acc.Plan) != "" {
									s.mpQuietBadge(s.palPeek(), acc.Plan, true, false)
								}
								if loggedIn {
									s.mpStatusDotPill(s.palPeek(), "ok", s.tr("Connected"))
								} else {
									s.mpStatusDotPill(s.palPeek(), "muted", s.tr("Not signed in"))
								}
							})
							sub := signInHint
							if acc != nil && acc.LoggedIn {
								switch {
								case strings.TrimSpace(acc.Email) != "" && strings.TrimSpace(acc.Workspace) != "" && !strings.EqualFold(acc.Email, acc.Workspace):
									sub = fmt.Sprintf("%s · %s", acc.Email, acc.Workspace)
								case strings.TrimSpace(acc.Email) != "":
									sub = acc.Email
								case strings.TrimSpace(acc.Workspace) != "":
									sub = acc.Workspace
								case strings.TrimSpace(acc.AuthMethod) != "":
									sub = fmt.Sprintf("%s · %s", desc.Name, acc.AuthMethod)
								default:
									sub = fmt.Sprintf(s.tr("%s account signed in"), desc.Name)
								}
							}
							ui.Text(sub).Style(
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true), style.Ellipsis("…"),
							)
						})
					})
				})

				// Calm Execution Agent Scope Strip (unified with Custom Providers)
				ui.Row().Style(
					style.Width(style.Fill), style.Padding(9, 15), style.Gap(8), style.Align(style.Center), style.Wrap(true),
					style.BorderWidth(1, 0, 0, 0),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(settingsGlassTint(p, 0.26, 0.22)),
							style.BorderColor(p.BorderSubtle),
						)
					}),
				).Children(func() {
					ui.Text(s.trSig("Execution agents")).Style(
						style.FontSize(11), style.FontWeight(560),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
					)
					s.mpQuietAgentChip(s.palPeek(), rtID)
					ui.Text(func() string {
						_ = rx.language.Get()
						return scopeNoteFn()
					}).Style(
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true), style.Ellipsis("…"),
					)
				})
			})

			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Wrap(true), style.Padding(0, 2)).Children(func() {
				ui.Text(func() string {
					_ = rx.language.Get()
					_, visible, _, _ := computeModels()
					return fmt.Sprintf("%s (%d)", s.tr("Models"), len(visible))
				}).Style(
					style.FontSize(12.5), style.FontWeight(620),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
				ui.Spacer()
				ui.Show(func() bool {
					nativeModels, _, _, q := computeModels()
					return len(nativeModels) >= 4 || q != ""
				}, func() {
					ui.Box().Style(style.Width(200), style.NoShrink(true)).Children(func() {
						s.glassSearchInput("mp-login-search-"+rtID, loginSearchSig, s.trSig("Search models…"), 30)
					})
				})
			})

			ui.Show(func() bool {
				nativeModels, _, _, _ := computeModels()
				return len(nativeModels) > 0
			}, func() {
				s.mpCapabilityFilterBarReactive("mp-login-"+rtID, &s.mp.loginCapFilter, func() bool {
					_, _, hasSpeed, _ := computeModels()
					return hasSpeed
				})
			})

			ui.Dynamic(func() {
				_ = rx.language.Get()
				nativeModels, visible, _, _ := computeModels()
				if len(nativeModels) == 0 {
					s.settingsFlatGroup(s.palPeek(), "", func() {
						nebulaEmptyState(s.pal, kubai.KeyRound(), s.trSig("No models available"), func() string {
							_ = rx.language.Get()
							return signInHintFn()
						}, "", nil)
					})
				} else if len(visible) == 0 {
					s.settingsFlatGroup(s.palPeek(), "", func() {
						nebulaEmptyState(s.pal, kubai.Search(), s.trSig("No matching models"), "", "", nil)
					})
				}
			})
		})
	}

	cols := 2
	if narrow {
		cols = 1
	}

	findNativeModel := func(id string) (domain.ModelInfo, bool) {
		for _, m := range s.detectedExclusiveLoginModels(rtID) {
			if m.ID == id {
				return m, true
			}
		}
		return domain.ModelInfo{}, false
	}

	renderLoginRow := func(r mpNativeCardRow) {
		ids := []string{r.id0}
		if r.count > 1 {
			ids = append(ids, r.id1)
		}
		ui.Box().Key(fmt.Sprintf("mp-login-grid-%s-%d", rtID, r.rowIdx)).Style(style.Width(style.Fill), style.Padding(0, 0, 10, 0)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
				rendered := 0
				for _, mid := range ids {
					m, found := findNativeModel(mid)
					if !found {
						continue
					}
					rendered++
					caps := m.ResolveCapabilities(rtID)
					s.mpModelCard(s.palPeek(), mpModelCardOpts{
						Key:         "mp-login-card-" + rtID + "-" + m.ID,
						LogoRuntime: rtID,
						LogoModelID: m.ID,
						Name:        m.Name,
						ModelID:     m.ID,
						Caps:        caps,
						TopRight: func() {
							if m.IsDefault {
								s.mpQuietBadge(s.palPeek(), s.tr("Default"), true, false)
							}
						},
						FooterLeft: func() {
							s.mpQuietAgentChip(s.palPeek(), rtID)
						},
					})
				}
				for pad := rendered; pad < r.cols; pad++ {
					mpModelCardGridPlaceholder()
				}
			})
		})
	}

	buildCardRows := func(includeHeader bool) []mpNativeCardRow {
		_, visible, _, _ := computeModels()
		probeRev := rx.probesRev.Get()
		lang := rx.language.Get()
		rowCount := (len(visible) + cols - 1) / cols
		capN := rowCount
		if includeHeader {
			capN++
		}
		out := make([]mpNativeCardRow, 0, capN)
		if includeHeader {
			out = append(out, mpNativeCardRow{key: "__login_hdr__" + rtID, isHeader: true})
		}
		for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
			start := rowIdx * cols
			end := min(start+cols, len(visible))
			item := mpNativeCardRow{
				rowIdx: rowIdx,
				cols:   cols,
				count:  end - start,
				id0:    visible[start].ID,
				rev:    probeRev,
				lang:   lang,
			}
			if end-start > 1 {
				item.id1 = visible[start+1].ID
			}
			item.key = fmt.Sprintf("r:%d:%s|%s", rowIdx, item.id0, item.id1)
			out = append(out, item)
		}
		return out
	}

	if narrow {
		renderLoginHeader()
		ui.For(func() []mpNativeCardRow { return buildCardRows(false) }, func(r mpNativeCardRow) string { return r.key }, renderLoginRow)
		return
	}

	listEl := ui.List(
		func() []mpNativeCardRow { return buildCardRows(true) },
		func(r mpNativeCardRow) string { return r.key },
		func(r mpNativeCardRow, _ ui.ListRow) {
			if r.isHeader {
				renderLoginHeader()
				return
			}
			renderLoginRow(r)
		},
	)
	listEl.TrackScroll(s.mp.loginList.ensureScroll())
	s.mp.loginList.boundsFn = listEl.Bounds
	s.mp.loginList.scrollTo = listEl.ScrollTo
	listEl.Key("mp-login-list-"+rtID).
		Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0), style.Padding(0, 14, 14, 0)).
		ScrollbarInsets(style.Pad(4, 0, 10, 0))
}

// settingsModelProvidersEmptyWelcome renders a clean onboarding view when the user
// has neither any logged-in official CLI accounts nor any custom providers configured yet.
func (s *desktop) settingsModelProvidersEmptyWelcome(_ palette) {
	ui.Column().Style(style.Width(style.Fill), style.Gap(14)).Children(func() {
		s.settingsFlatGroup(s.palPeek(), "", func() {
			nebulaEmptyState(s.pal, kubai.Layers(),
				s.trSig("No connected model providers"),
				s.trSig("Sign in to an official CLI account (Codex, Claude Code, AGY) or add any custom API provider to inspect and use models here."),
				s.trSig("Add provider"),
				s.openAddProviderWizard,
			)
		})
	})
}

func modelCatalogMatches(q string, fields ...string) bool {
	if q == "" {
		return true
	}
	for _, value := range fields {
		if strings.Contains(strings.ToLower(value), q) {
			return true
		}
	}
	return false
}

func (s *desktop) connectLocalMagpie(st *app.MagpieStatus) {
	if s.settingsSaving || st == nil || !st.Running || st.Error != "" || len(st.Models) == 0 {
		return
	}
	if idx := s.configuredLocalMagpie(s.settingsDraft.ModelProviders); idx >= 0 {
		s.selectModelProvider(s.settingsDraft.ModelProviders[idx].ID)
		return
	}
	s.addAndSaveModelProvider(s.detectedMagpieProvider(st))
}

func (s *desktop) providerIsCustomID(id string, providers []domain.CustomModelProvider) bool {
	return slices.ContainsFunc(providers, func(p domain.CustomModelProvider) bool {
		return p.ID == id
	})
}
