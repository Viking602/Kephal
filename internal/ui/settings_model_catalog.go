package ui

import (
	"fmt"
	"slices"
	"strings"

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

// --- Subscription / OAuth Login Provider Detail View (Claude Code / AGY / DimAgent) ---

func (s *desktop) settingsExclusiveLoginProviderDetail(c *ui.Context, p palette, rtID string, narrow bool) {
	rtID = strings.ToLower(strings.TrimSpace(rtID))
	desc, ok := domain.RuntimeByID(rtID)
	if !ok {
		desc = domain.RuntimeDescriptor{ID: rtID, Name: runtimeName(rtID), Short: runtimeShortName(rtID)}
	}
	acc := s.resolvedExclusiveLoginAccount(rtID)
	loggedIn := s.isLoginAccountConnected(rtID)
	nativeModels := s.detectedExclusiveLoginModels(rtID)

	q := strings.ToLower(strings.TrimSpace(s.mp.loginModelQuery))
	hasSpeed := false
	visible := make([]domain.ModelInfo, 0, len(nativeModels))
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

	title := s.loginProviderDisplayName(rtID)
	authBadge := s.loginProviderAuthBadge(rtID)
	var signInHint, scopeNote string
	switch rtID {
	case "claude":
		signInHint = s.tr("Sign in with Claude Code (`claude login`) to load OAuth subscription models.")
		scopeNote = s.tr("OAuth login models apply only within Claude Code sessions.")
	case "agy":
		signInHint = s.tr("Sign in with AGY (`agy`) to load Google account models.")
		scopeNote = s.tr("Google login models apply only within AGY sessions.")
	case "dim":
		signInHint = s.tr("Sign in with DimAgent OAuth to load Dim native models.")
		scopeNote = s.tr("OAuth login models apply only within DimAgent sessions.")
	default:
		signInHint = fmt.Sprintf(s.tr("Sign in with %s to load native account models."), desc.Name)
		scopeNote = fmt.Sprintf(s.tr("Native account models apply only within %s sessions."), desc.Name)
	}

	renderLoginHeader := func() {
		ui.Column(c).FillWidth().Gap(10).Padding(0, 0, 10, 0).Children(func() {
			// 1. Clean Cindy-style Subscription / Login Provider Hero Card
			ui.Column(c.Key("mp-login-hero-"+rtID)).FillWidth().Radius(radiusCard).Clip().
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
				Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
				ui.Row(c).FillWidth().Padding(12, 15).Gap(12).AlignItems(ui.Center).Wrap().Children(func() {
					tone := ""
					if loggedIn {
						tone = "success"
					}
					s.mpBrandTileNamed(c, p, rtID, title, 36, tone)

					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
							ui.Text(c, title).FontSize(15).FontWeight(660).TextColor(p.Text).SingleLine()
							if authBadge != "" {
								s.mpQuietBadge(c, p, authBadge, false, false)
							}
							if acc != nil && strings.TrimSpace(acc.Plan) != "" {
								s.mpQuietBadge(c, p, acc.Plan, true, false)
							}
							if loggedIn {
								s.mpStatusDotPill(c, p, "ok", s.tr("Connected"))
							} else {
								s.mpStatusDotPill(c, p, "muted", s.tr("Not signed in"))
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
						ui.Text(c, sub).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
					})
				})

				// Calm Execution Agent Scope Strip (unified with Custom Providers)
				ui.Row(c).FillWidth().Padding(9, 15).Gap(8).AlignItems(ui.Center).Wrap().
					Background(settingsGlassTint(p, 0.26, 0.22)).
					BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Text(c, s.tr("Execution agents")).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
					s.mpQuietAgentChip(c, p, rtID)
					ui.Text(c, scopeNote).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
				})
			})

			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Padding(0, 2).Children(func() {
				ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Models"), len(visible))).
					FontSize(12.5).FontWeight(620).TextColor(p.TextSubtle).SingleLine()
				ui.Spacer(c)
				if len(nativeModels) >= 4 || q != "" {
					ui.Box(c).Width(200).Shrink(0).Children(func() {
						s.glassSearchInput(c, p, "mp-login-search-"+rtID, &s.mp.loginModelQuery, s.tr("Search models…"), 30)
					})
				}
			})

			if len(nativeModels) > 0 {
				s.mpCapabilityFilterBar(c, p, "mp-login-"+rtID, &s.mp.loginCapFilter, hasSpeed)
			}
			if len(nativeModels) == 0 {
				s.settingsFlatGroup(c, p, "", func() {
					nebulaEmptyState(c, p, kubai.KeyRound(), s.tr("No models available"), signInHint, "", nil)
				})
			} else if len(visible) == 0 {
				s.settingsFlatGroup(c, p, "", func() {
					nebulaEmptyState(c, p, kubai.Search(), s.tr("No matching models"), "", "", nil)
				})
			}
		})
	}

	cols := 2
	if narrow {
		cols = 1
	}
	renderLoginRow := func(rowIdx int) {
		start := rowIdx * cols
		end := min(start+cols, len(visible))
		ui.Box(c.Key(fmt.Sprintf("mp-login-grid-%s-%d", rtID, rowIdx))).FillWidth().Padding(0, 0, 10, 0).Children(func() {
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
				for _, mItem := range visible[start:end] {
					m := mItem
					caps := m.ResolveCapabilities(rtID)
					s.mpModelCard(c, p, mpModelCardOpts{
						Key:         "mp-login-card-" + rtID + "-" + m.ID,
						LogoRuntime: rtID,
						LogoModelID: m.ID,
						Name:        m.Name,
						ModelID:     m.ID,
						Caps:        caps,
						TopRight: func() {
							if m.IsDefault {
								s.mpQuietBadge(c, p, s.tr("Default"), true, false)
							}
						},
						FooterLeft: func() {
							s.mpQuietAgentChip(c, p, rtID)
						},
					})
				}
				for pad := end - start; pad < cols; pad++ {
					mpModelCardGridPlaceholder(c)
				}
			})
		})
	}

	rowCount := (len(visible) + cols - 1) / cols
	if narrow {
		renderLoginHeader()
		for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
			renderLoginRow(rowIdx)
		}
		return
	}

	totalItems := 1 + rowCount
	s.mp.loginList.Key = func(i int) any {
		if i == 0 {
			return "__login_hdr__" + rtID
		}
		start := (i - 1) * cols
		if start < len(visible) {
			return visible[start].ID
		}
		return i
	}
	ui.List(c.Key("mp-login-list-"+rtID), &s.mp.loginList, totalItems, func(i int) {
		if i == 0 {
			renderLoginHeader()
			return
		}
		renderLoginRow(i - 1)
	}).FillWidth().Grow(1).MinHeight(0).Padding(0, 14, 14, 0).ScrollbarInsets(4, 0, 10, 0)
}

// settingsModelProvidersEmptyWelcome renders a clean onboarding view when the user
// has neither any logged-in official CLI accounts nor any custom providers configured yet.
func (s *desktop) settingsModelProvidersEmptyWelcome(c *ui.Context, p palette) {
	ui.Column(c).FillWidth().Gap(14).Children(func() {
		s.settingsFlatGroup(c, p, "", func() {
			nebulaEmptyState(c, p, kubai.Layers(),
				s.tr("No connected model providers"),
				s.tr("Sign in to an official CLI account (Codex, Claude Code, AGY) or add any custom API provider to inspect and use models here."),
				s.tr("Add provider"),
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
