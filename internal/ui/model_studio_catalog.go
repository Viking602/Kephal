package ui

import (
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

// pickerProviderGroup represents a real model source (a signed-in official CLI account,
// a user-configured custom provider, or Pi local models) in the Cindy-style Model Picker.
// Unlogged-in official CLI accounts are never included.
type pickerProviderGroup struct {
	Key       string // "codex", "claude", "agy", "dim", "prov:<id>", "local:pi"
	Name      string // e.g. "OpenAI (Codex)", "Claude Code", "AGY", "DeepSeek", "Pi 本地"
	ShortName string // compact name for tooltips / subtitles
	BrandID   string // icon hint: "codex", "claude", "agy", "dim", "pi", or custom provider ID
	LoginRT   string // non-empty for official CLI login accounts
	CustomID  string // non-empty for custom model providers
	Probing   bool
	Models    []pickerCanonicalModel
}

// pickerCanonicalModel represents a single deduplicated model in the Model Picker
// along with the exact set of execution Agents allowed to run it.
type pickerCanonicalModel struct {
	GroupKey       string
	GroupName      string
	CanonicalKey   string
	DisplayName    string
	Description    string
	PrimaryRT      string
	PrimaryModel   domain.ModelInfo
	EligibleAgents []string          // ordered runnable Agents for this model
	ModelIDByRT    map[string]string // rt -> exact model ID for OnSelectModel(rt, modelID)
	ClientLocked   bool              // true for AGY & Claude Code OAuth (and DimAgent native)
}

func pickerGroupAccent(g pickerProviderGroup, p palette) (acc, acc2 ui.Color) {
	if g.LoginRT != "" {
		spec := agentColors(g.LoginRT, p.Dark)
		return spec.Acc, spec.Acc2
	}
	if g.Key == "local:pi" {
		spec := agentColors("pi", p.Dark)
		return spec.Acc, spec.Acc2
	}
	if g.CustomID != "" {
		_, fg, _ := monogramStyle(g.Name, p.Dark)
		return fg, fg
	}
	return p.Accent, p.PrimaryFill
}

func cleanBridgedCodexDisplayName(name, bareID string) string {
	n := strings.TrimSpace(name)
	for _, suf := range []string{" (openai-codex)", " (openai)", " (OpenAI-Codex)", " (OpenAI)"} {
		if strings.HasSuffix(n, suf) {
			n = strings.TrimSpace(strings.TrimSuffix(n, suf))
		}
	}
	if n == "" {
		return bareID
	}
	return n
}

func stripBridgedCodexPrefix(id string) string {
	trimmed := strings.TrimSpace(id)
	low := strings.ToLower(trimmed)
	if strings.HasPrefix(low, "openai-codex/") {
		return strings.TrimSpace(trimmed[len("openai-codex/"):])
	}
	if strings.HasPrefix(low, "openai/") {
		return strings.TrimSpace(trimmed[len("openai/"):])
	}
	return trimmed
}

func stripCustomProviderPrefix(provID, modelID string) string {
	trimmed := strings.TrimSpace(modelID)
	prefix := strings.ToLower(strings.TrimSpace(provID)) + "/"
	if prefix != "/" && strings.HasPrefix(strings.ToLower(trimmed), prefix) {
		return strings.TrimSpace(trimmed[len(prefix):])
	}
	return trimmed
}

func mergeModelInfoMeta(base, extra domain.ModelInfo) domain.ModelInfo {
	out := base
	if strings.TrimSpace(out.Name) == "" {
		out.Name = extra.Name
	}
	if strings.TrimSpace(out.Description) == "" {
		out.Description = extra.Description
	}
	if strings.TrimSpace(out.ResolvedID) == "" {
		out.ResolvedID = extra.ResolvedID
	}
	if len(out.Efforts) == 0 && len(extra.Efforts) > 0 {
		out.Efforts = append([]domain.EffortLevel(nil), extra.Efforts...)
		if out.DefaultEffort == domain.EffortDefault {
			out.DefaultEffort = extra.DefaultEffort
		}
	}
	if out.ContextWindow == nil && extra.ContextWindow != nil {
		cp := *extra.ContextWindow
		out.ContextWindow = &cp
	}
	if out.MaxTokens == 0 && extra.MaxTokens > 0 {
		out.MaxTokens = extra.MaxTokens
	}
	if len(out.ServiceTiers) == 0 && len(extra.ServiceTiers) > 0 {
		out.ServiceTiers = append([]domain.ServiceTierOption(nil), extra.ServiceTiers...)
		if out.DefaultServiceTier == domain.TierDefault {
			out.DefaultServiceTier = extra.DefaultServiceTier
		}
	}
	if extra.IsDefault {
		out.IsDefault = true
	}
	return out
}

func (s *desktop) buildPickerCatalog(opts composerPickerOpts) []pickerProviderGroup {
	var groups []pickerProviderGroup

	// 1. Official Signed-In CLI Accounts (STRICTLY hide unlogged-in CLIs).

	// 1a. OpenAI (Codex) — shareable across Codex and ANY installed runtime supporting
	// OpenAI Responses API (e.g. Pi, DimAgent, and future OpenAI Responses runtimes).
	if s.isLoginAccountConnected("codex") {
		codexAvail := s.probes["codex"].Available
		codexProbing := s.isProbingRuntime("codex")
		syncRTs := domain.CodexSyncRuntimeIDs()
		anySyncAvail := false
		for _, srt := range syncRTs {
			if s.probes[srt].Available {
				anySyncAvail = true
				break
			}
		}
		if codexAvail || codexProbing || anySyncAvail {
			g := pickerProviderGroup{
				Key:       "codex",
				Name:      "OpenAI (Codex)",
				ShortName: "Codex",
				BrandID:   "codex",
				LoginRT:   "codex",
				Probing:   codexProbing,
			}
			idxBySlug := make(map[string]int)

			if codexAvail {
				for _, m := range s.runtimeModels("codex") {
					if strings.TrimSpace(m.CustomProviderID) != "" {
						continue
					}
					slug := strings.ToLower(strings.TrimSpace(m.ID))
					if slug == "" {
						continue
					}
					if _, exists := idxBySlug[slug]; exists {
						continue
					}
					name := strings.TrimSpace(m.Name)
					if name == "" {
						name = m.ID
					}
					idxBySlug[slug] = len(g.Models)
					g.Models = append(g.Models, pickerCanonicalModel{
						GroupKey:       g.Key,
						GroupName:      g.Name,
						CanonicalKey:   "codex:" + slug,
						DisplayName:    name,
						Description:    cleanModelDescription(name, m.Description),
						PrimaryRT:      "codex",
						PrimaryModel:   m,
						EligibleAgents: []string{"codex"},
						ModelIDByRT:    map[string]string{"codex": m.ID},
						ClientLocked:   false,
					})
				}
			}

			for _, syncRT := range syncRTs {
				if !s.probes[syncRT].Available {
					continue
				}
				for _, m := range s.runtimeModels(syncRT) {
					if !s.isBridgedCodexModel(syncRT, m) {
						continue
					}
					bare := stripBridgedCodexPrefix(m.ID)
					slug := strings.ToLower(bare)
					if slug == "" {
						continue
					}
					if idx, exists := idxBySlug[slug]; exists {
						cm := &g.Models[idx]
						if !slices.Contains(cm.EligibleAgents, syncRT) {
							cm.EligibleAgents = append(cm.EligibleAgents, syncRT)
						}
						cm.ModelIDByRT[syncRT] = m.ID
						cm.PrimaryModel = mergeModelInfoMeta(cm.PrimaryModel, m)
					} else {
						name := cleanBridgedCodexDisplayName(m.Name, bare)
						idxBySlug[slug] = len(g.Models)
						g.Models = append(g.Models, pickerCanonicalModel{
							GroupKey:       g.Key,
							GroupName:      g.Name,
							CanonicalKey:   "codex:" + slug,
							DisplayName:    name,
							Description:    cleanModelDescription(name, m.Description),
							PrimaryRT:      syncRT,
							PrimaryModel:   m,
							EligibleAgents: []string{syncRT},
							ModelIDByRT:    map[string]string{syncRT: m.ID},
							ClientLocked:   false,
						})
					}
				}
			}

			if len(g.Models) > 0 || g.Probing {
				groups = append(groups, g)
			}
		}
	}

	// 1b. Client-locked official accounts: Claude Code OAuth, AGY Google Login, DimAgent OAuth.
	for _, rt := range []string{"claude", "agy", "dim"} {
		if !s.isLoginAccountConnected(rt) {
			continue
		}
		avail := s.probes[rt].Available
		probing := s.isProbingRuntime(rt)
		if !avail && !probing {
			continue
		}
		g := pickerProviderGroup{
			Key:       rt,
			Name:      s.loginProviderDisplayName(rt),
			ShortName: runtimeShortName(rt),
			BrandID:   rt,
			LoginRT:   rt,
			Probing:   probing,
		}
		seen := make(map[string]bool)
		if avail {
			for _, m := range s.runtimeModels(rt) {
				if strings.TrimSpace(m.CustomProviderID) != "" {
					continue
				}
				if s.isBridgedCodexModel(rt, m) {
					continue
				}
				if opts.ExcludeOrchestrator && s.isAGYOrchestrator(rt, m.ID) {
					continue
				}
				slug := strings.ToLower(strings.TrimSpace(m.ID))
				if slug == "" || seen[slug] {
					continue
				}
				seen[slug] = true
				name := strings.TrimSpace(m.Name)
				if name == "" {
					name = m.ID
				}
				g.Models = append(g.Models, pickerCanonicalModel{
					GroupKey:       g.Key,
					GroupName:      g.Name,
					CanonicalKey:   rt + ":" + slug,
					DisplayName:    name,
					Description:    cleanModelDescription(name, m.Description),
					PrimaryRT:      rt,
					PrimaryModel:   m,
					EligibleAgents: []string{rt},
					ModelIDByRT:    map[string]string{rt: m.ID},
					ClientLocked:   true,
				})
			}
		}
		if len(g.Models) > 0 || (g.Probing && rt != "dim") {
			groups = append(groups, g)
		}
	}

	// 2. Configured & Active Custom Model Providers (deduplicated across compatible installed Agents; never AGY).
	customRTs := domain.CustomProviderRuntimeIDs()
	var provOrder []string
	provNameByID := make(map[string]string)
	provSeen := make(map[string]bool)

	for _, prov := range s.runtimeSettings.ModelProviders {
		id := strings.TrimSpace(prov.ID)
		if id == "" || !prov.Enabled {
			continue
		}
		low := strings.ToLower(id)
		if !provSeen[low] {
			provSeen[low] = true
			provOrder = append(provOrder, id)
			name := strings.TrimSpace(prov.Name)
			if name == "" {
				name = id
			}
			provNameByID[low] = name
		}
	}
	// Also pick up any custom models attached directly to probe results (e.g. local Magpie / tests).
	for _, rt := range customRTs {
		if !s.probes[rt].Available {
			continue
		}
		for _, m := range s.runtimeModels(rt) {
			pid := strings.TrimSpace(m.CustomProviderID)
			if pid == "" {
				continue
			}
			low := strings.ToLower(pid)
			if !provSeen[low] {
				provSeen[low] = true
				provOrder = append(provOrder, pid)
				if p, ok := s.findDraftOrSavedProvider(pid); ok && strings.TrimSpace(p.Name) != "" {
					provNameByID[low] = strings.TrimSpace(p.Name)
				} else if strings.EqualFold(pid, "magpie") {
					provNameByID[low] = "Magpie"
				} else {
					provNameByID[low] = pid
				}
			}
		}
	}

	for _, provID := range provOrder {
		lowProv := strings.ToLower(provID)
		dispName := provNameByID[lowProv]
		if dispName == "" {
			dispName = provID
		}
		g := pickerProviderGroup{
			Key:       "prov:" + provID,
			Name:      dispName,
			ShortName: dispName,
			BrandID:   provID,
			CustomID:  provID,
		}
		idxBySlug := make(map[string]int)
		for _, rt := range customRTs {
			if !s.probes[rt].Available {
				continue
			}
			for _, m := range s.runtimeModels(rt) {
				if !strings.EqualFold(strings.TrimSpace(m.CustomProviderID), provID) {
					continue
				}
				slug := strings.ToLower(stripCustomProviderPrefix(provID, m.ID))
				if slug == "" {
					slug = strings.ToLower(strings.TrimSpace(m.ResolvedID))
				}
				if slug == "" {
					continue
				}
				if idx, exists := idxBySlug[slug]; exists {
					cm := &g.Models[idx]
					if !slices.Contains(cm.EligibleAgents, rt) {
						cm.EligibleAgents = append(cm.EligibleAgents, rt)
					}
					cm.ModelIDByRT[rt] = m.ID
					cm.PrimaryModel = mergeModelInfoMeta(cm.PrimaryModel, m)
					if cm.Description == "" {
						cm.Description = cleanModelDescription(cm.DisplayName, m.Description)
					}
				} else {
					name := strings.TrimSpace(m.Name)
					if name == "" {
						name = stripCustomProviderPrefix(provID, m.ID)
					}
					idxBySlug[slug] = len(g.Models)
					g.Models = append(g.Models, pickerCanonicalModel{
						GroupKey:       g.Key,
						GroupName:      g.Name,
						CanonicalKey:   g.Key + ":" + slug,
						DisplayName:    name,
						Description:    cleanModelDescription(name, m.Description),
						PrimaryRT:      rt,
						PrimaryModel:   m,
						EligibleAgents: []string{rt},
						ModelIDByRT:    map[string]string{rt: m.ID},
						ClientLocked:   false,
					})
				}
			}
		}
		if len(g.Models) > 0 {
			groups = append(groups, g)
		}
	}

	// 3. Pi Local Models (non-custom, non-Codex-bridged models such as local Ollama).
	if s.probes["pi"].Available {
		localModels := s.detectedExclusiveLoginModels("pi")
		if len(localModels) > 0 {
			g := pickerProviderGroup{
				Key:       "local:pi",
				Name:      s.tr("Pi Local"),
				ShortName: "Pi",
				BrandID:   "pi",
			}
			seen := make(map[string]bool)
			for _, m := range localModels {
				slug := strings.ToLower(strings.TrimSpace(m.ID))
				if slug == "" || seen[slug] {
					continue
				}
				seen[slug] = true
				name := strings.TrimSpace(m.Name)
				if name == "" {
					name = m.ID
				}
				g.Models = append(g.Models, pickerCanonicalModel{
					GroupKey:       g.Key,
					GroupName:      g.Name,
					CanonicalKey:   "local:pi:" + slug,
					DisplayName:    name,
					Description:    cleanModelDescription(name, m.Description),
					PrimaryRT:      "pi",
					PrimaryModel:   m,
					EligibleAgents: []string{"pi"},
					ModelIDByRT:    map[string]string{"pi": m.ID},
					ClientLocked:   false,
				})
			}
			if len(g.Models) > 0 {
				groups = append(groups, g)
			}
		}
	}

	// 4. Enforce read-only / locked runtime sessions (e.g. task sessions).
	if (opts.ReadOnly || !opts.AllowSwitchRT) && opts.RuntimeID != "" {
		lockedRT := opts.RuntimeID
		filtered := make([]pickerProviderGroup, 0, len(groups))
		hasActiveModel := false
		activeTarget := strings.TrimSpace(opts.Model)
		if activeTarget == "" {
			activeTarget = strings.TrimSpace(opts.FallbackModel)
		}
		for _, g := range groups {
			kept := make([]pickerCanonicalModel, 0, len(g.Models))
			for _, cm := range g.Models {
				if !slices.Contains(cm.EligibleAgents, lockedRT) {
					continue
				}
				mid := cm.ModelIDByRT[lockedRT]
				copyCM := cm
				copyCM.PrimaryRT = lockedRT
				copyCM.EligibleAgents = []string{lockedRT}
				copyCM.ModelIDByRT = map[string]string{lockedRT: mid}
				if info, ok := s.findModel(lockedRT, mid); ok {
					copyCM.PrimaryModel = info
				}
				if activeTarget != "" && (strings.EqualFold(mid, activeTarget) || copyCM.PrimaryModel.MatchesID(activeTarget)) {
					hasActiveModel = true
				}
				kept = append(kept, copyCM)
			}
			if len(kept) > 0 {
				g.Models = kept
				filtered = append(filtered, g)
			}
		}
		if !hasActiveModel && activeTarget != "" {
			fallbackName := displayModelName(s, lockedRT, opts.Model, opts.FallbackModel)
			mInfo := domain.ModelInfo{ID: activeTarget, Name: fallbackName}
			if found, ok := s.findModel(lockedRT, activeTarget); ok {
				mInfo = found
			}
			g := pickerProviderGroup{
				Key:       lockedRT,
				Name:      s.loginProviderDisplayName(lockedRT),
				ShortName: runtimeShortName(lockedRT),
				BrandID:   lockedRT,
				LoginRT:   lockedRT,
				Models: []pickerCanonicalModel{{
					GroupKey:       lockedRT,
					GroupName:      s.loginProviderDisplayName(lockedRT),
					CanonicalKey:   lockedRT + ":" + strings.ToLower(activeTarget),
					DisplayName:    fallbackName,
					PrimaryRT:      lockedRT,
					PrimaryModel:   mInfo,
					EligibleAgents: []string{lockedRT},
					ModelIDByRT:    map[string]string{lockedRT: activeTarget},
					ClientLocked:   lockedRT == "agy" || lockedRT == "claude" || lockedRT == "dim",
				}},
			}
			filtered = append([]pickerProviderGroup{g}, filtered...)
		}
		return filtered
	}

	return groups
}

func (s *desktop) canonicalMatchesModelID(cm pickerCanonicalModel, rt, targetID string) bool {
	targetID = strings.TrimSpace(targetID)
	if targetID == "" {
		return false
	}
	mid, ok := cm.ModelIDByRT[rt]
	if !ok {
		return false
	}
	if strings.EqualFold(strings.TrimSpace(mid), targetID) {
		return true
	}
	if info, found := s.findModel(rt, mid); found && info.MatchesID(targetID) {
		return true
	}
	return rt == cm.PrimaryRT && cm.PrimaryModel.MatchesID(targetID)
}

func (s *desktop) isCanonicalModelSelected(cm pickerCanonicalModel, opts composerPickerOpts) bool {
	if opts.RuntimeID == "" || !slices.Contains(cm.EligibleAgents, opts.RuntimeID) {
		return false
	}
	activeModel := strings.TrimSpace(opts.Model)
	if activeModel != "" {
		return s.canonicalMatchesModelID(cm, opts.RuntimeID, activeModel)
	}
	if fb := strings.TrimSpace(opts.FallbackModel); fb != "" {
		return s.canonicalMatchesModelID(cm, opts.RuntimeID, fb)
	}
	return opts.RuntimeID == cm.PrimaryRT && cm.PrimaryModel.IsDefault
}

func (s *desktop) findCanonicalPickerModel(groups []pickerProviderGroup, rt, effModelID, rawModel, fallbackModel string) pickerCanonicalModel {
	var candidates []string
	if id := strings.TrimSpace(effModelID); id != "" {
		candidates = append(candidates, id)
	}
	if id := strings.TrimSpace(rawModel); id != "" && !slices.Contains(candidates, id) {
		candidates = append(candidates, id)
	}
	// Only fall back to runtime default model when no explicit model is selected on the session.
	if strings.TrimSpace(rawModel) == "" {
		if id := strings.TrimSpace(fallbackModel); id != "" && !slices.Contains(candidates, id) {
			candidates = append(candidates, id)
		}
	}
	for _, cand := range candidates {
		for _, g := range groups {
			for _, cm := range g.Models {
				if !slices.Contains(cm.EligibleAgents, rt) {
					continue
				}
				if s.canonicalMatchesModelID(cm, rt, cand) {
					return cm
				}
			}
		}
	}
	// Fallback when committed model isn't in current catalog (e.g., ad-hoc ID or signed-out CLI).
	locked := rt == "agy" || rt == "dim"
	if rt == "claude" {
		// Only native Claude Code models are client-locked; custom provider models stay unlocked.
		locked = true
		if info, ok := s.findModel(rt, effModelID); ok && strings.TrimSpace(info.CustomProviderID) != "" {
			locked = false
		}
	}
	var eligible []string
	idMap := map[string]string{}
	if rt != "" {
		eligible = []string{rt}
		idMap[rt] = effModelID
	}
	return pickerCanonicalModel{
		DisplayName:    displayModelName(s, rt, rawModel, fallbackModel),
		PrimaryRT:      rt,
		EligibleAgents: eligible,
		ModelIDByRT:    idMap,
		ClientLocked:   locked,
	}
}

// recentModelPick remembers a recently selected (model, execution agent, effort) combo
// for the Cindy-style Recent ("最近") rail tab.
type recentModelPick struct {
	CanonicalKey string
	RuntimeID    string
	ModelID      string
	Effort       domain.EffortLevel
}

func (s *desktop) canonicalPreferredTarget(cm pickerCanonicalModel, currentRT string) (rt, modelID string) {
	if s.modelPreferredAgent != nil {
		if prefRT := strings.TrimSpace(s.modelPreferredAgent[cm.CanonicalKey]); prefRT != "" && slices.Contains(cm.EligibleAgents, prefRT) {
			if mid := strings.TrimSpace(cm.ModelIDByRT[prefRT]); mid != "" {
				return prefRT, mid
			}
		}
	}
	return s.canonicalSelectTarget(cm, currentRT)
}

func (s *desktop) setCanonicalPreferredAgent(cm pickerCanonicalModel, rt string) {
	if cm.CanonicalKey == "" || rt == "" {
		return
	}
	if s.modelPreferredAgent == nil {
		s.modelPreferredAgent = make(map[string]string)
	}
	s.modelPreferredAgent[cm.CanonicalKey] = rt
}

func (s *desktop) setCanonicalPreferredEffort(cm pickerCanonicalModel, eff domain.EffortLevel) {
	if cm.CanonicalKey == "" {
		return
	}
	if s.modelPreferredEffort == nil {
		s.modelPreferredEffort = make(map[string]domain.EffortLevel)
	}
	s.modelPreferredEffort[cm.CanonicalKey] = eff
}

func (s *desktop) resolvedCanonicalEffort(
	cm pickerCanonicalModel,
	rowRT, rowModelID string,
	selected bool,
	activeEff domain.EffortLevel,
) (domain.EffortLevel, []domain.EffortLevel) {
	mEfforts := s.pickerEffortsForModel(rowRT, rowModelID)
	if len(mEfforts) == 0 && len(cm.PrimaryModel.Efforts) > 0 {
		mEfforts = cm.PrimaryModel.Efforts
	}
	if len(mEfforts) == 0 {
		return domain.EffortDefault, nil
	}
	if selected {
		return s.resolvedEffort(rowRT, rowModelID, activeEff), mEfforts
	}
	if s.modelPreferredEffort != nil {
		if pref, ok := s.modelPreferredEffort[cm.CanonicalKey]; ok && pref != "" && slices.Contains(mEfforts, pref) {
			return pref, mEfforts
		}
	}
	if !s.composingNew {
		if th, ok := s.current(); ok && th.ModelEfforts != nil {
			if saved, ok := th.ModelEfforts[domain.ModelEffortKey(rowRT, rowModelID)]; ok && saved != "" && slices.Contains(mEfforts, saved) {
				return saved, mEfforts
			}
		}
	}
	return s.resolvedEffort(rowRT, rowModelID, domain.EffortDefault), mEfforts
}

func (s *desktop) recordRecentModelPick(cm pickerCanonicalModel, rt, mid string, eff domain.EffortLevel) {
	if cm.CanonicalKey == "" || rt == "" || mid == "" {
		return
	}
	entry := recentModelPick{
		CanonicalKey: cm.CanonicalKey,
		RuntimeID:    rt,
		ModelID:      mid,
		Effort:       eff,
	}
	next := make([]recentModelPick, 0, 8)
	next = append(next, entry)
	for _, prev := range s.modelRecentPicks {
		if prev.CanonicalKey == entry.CanonicalKey && prev.RuntimeID == entry.RuntimeID {
			continue
		}
		next = append(next, prev)
		if len(next) >= 8 {
			break
		}
	}
	s.modelRecentPicks = next
}

func (s *desktop) formatPickerRowSubtitle(cm pickerCanonicalModel, rowRT string, showProvider bool) string {
	if s.isAGYOrchestrator(rowRT, cm.ModelIDByRT[rowRT]) {
		if showProvider && cm.GroupName != "" {
			return cm.GroupName + " · " + s.tr("Planner · Executor")
		}
		return s.tr("Planner · Executor")
	}
	if showProvider && cm.GroupName != "" {
		return cm.GroupName
	}
	caps := cm.PrimaryModel.ResolveCapabilities(rowRT)
	parts := make([]string, 0, 3)
	if caps.Reasoning {
		parts = append(parts, s.tr("Reasoning"))
	}
	if caps.Vision {
		parts = append(parts, s.tr("Vision"))
	}
	if caps.ToolCalling {
		parts = append(parts, s.tr("Tool calling"))
	}
	if len(parts) > 0 {
		return strings.Join(parts, " · ")
	}
	if cm.GroupName != "" {
		return cm.GroupName
	}
	return ""
}

func (s *desktop) canonicalSelectTarget(cm pickerCanonicalModel, currentRT string) (rt, modelID string) {
	if currentRT != "" && slices.Contains(cm.EligibleAgents, currentRT) {
		if mid := strings.TrimSpace(cm.ModelIDByRT[currentRT]); mid != "" {
			return currentRT, mid
		}
	}
	if len(cm.EligibleAgents) > 0 {
		rt = cm.EligibleAgents[0]
		if mid := strings.TrimSpace(cm.ModelIDByRT[rt]); mid != "" {
			return rt, mid
		}
	}
	return cm.PrimaryRT, cm.PrimaryModel.ID
}

func (s *desktop) isCanonicalFavorite(cm pickerCanonicalModel) bool {
	for rt, mid := range cm.ModelIDByRT {
		if s.isFavoriteModel(rt, mid) {
			return true
		}
	}
	return false
}

func (s *desktop) toggleCanonicalFavorite(cm pickerCanonicalModel) {
	if s.isCanonicalFavorite(cm) {
		for rt, mid := range cm.ModelIDByRT {
			if s.isFavoriteModel(rt, mid) {
				s.toggleFavoriteModel(rt, mid)
			}
		}
		return
	}
	rt := cm.PrimaryRT
	mid := cm.ModelIDByRT[rt]
	if mid == "" {
		mid = cm.PrimaryModel.ID
	}
	s.toggleFavoriteModel(rt, mid)
}

func (s *desktop) renderPickerGroupBadge(c *ui.Context, p palette, g pickerProviderGroup, size float32, active bool) {
	if g.LoginRT != "" {
		agentTileBadge(c, g.LoginRT, p.Dark, size, active)
		return
	}
	if g.Key == "local:pi" {
		agentTileBadge(c, "pi", p.Dark, size, active)
		return
	}
	tone := ""
	if active {
		tone = "accent"
	}
	s.mpBrandTileNamed(c, p, g.BrandID, g.Name, size, tone)
}
