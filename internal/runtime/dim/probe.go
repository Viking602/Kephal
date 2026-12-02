package dim

import (
	"context"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func dimCapabilities() map[string]agent.Capability {
	return map[string]agent.Capability{
		"approval":  {State: "supported"},
		"bypass":    {State: "supported"},
		"resume":    {State: "supported"},
		"interrupt": {State: "supported"},
		"stream":    {State: "supported"},
		"queue":     {State: "host_managed"},
		"steer":     {State: "supported"},
	}
}

func (a *Adapter) Preview(t domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	exeConfig := firstNonEmpty(cfg.Executable, a.Executable)
	res, err := resolveDimExecutable(exeConfig)
	exeName := "dimcode"
	if exeConfig != "" {
		exeName = exeConfig
	}
	resolvedPath := ""
	var args []string
	if err == nil && res.Path != "" {
		exeName = res.DisplayPath
		resolvedPath = res.DisplayPath
		args = append(args, res.PrefixArgs...)
	}
	if !res.IsAppServerBinary {
		args = append(args, "app-server")
	}
	args = append(args, "--no-ws", "--product-home", "<vortex-dim-home>")

	rpcParams := map[string]any{
		"protocolVersion":  protocolVersionMax,
		"permissionPolicy": map[string]any{"preset": mapPermissionPreset(t.Role, mode)},
	}
	if model := strings.TrimSpace(firstNonEmpty(t.Model, cfg.Model)); model != "" {
		if sel := parseModelSelection(model); sel != nil {
			rpcParams["model"] = sel
		}
	}
	modelPrefs := map[string]any{}
	if effort := domain.EffectiveEffort(t.Effort, cfg.Effort); effort != domain.EffortDefault {
		modelPrefs["reasoningEffort"] = mapEffortValue(effort)
	}
	if tier := domain.EffectiveServiceTier(t.ServiceTier, cfg.ServiceTier); tier == domain.TierFast || tier == domain.TierUltrafast {
		modelPrefs["serviceTier"] = domain.CodexWireServiceTier(tier)
	}
	if len(modelPrefs) > 0 {
		rpcParams["modelPreferences"] = modelPrefs
	}
	if extra, splitErr := agent.SplitArgs(cfg.ExtraArgs); splitErr == nil && len(extra) > 0 {
		args = append(args, extra...)
	}

	preview := agent.LaunchPreview{
		Executable:   exeName,
		ResolvedPath: resolvedPath,
		Args:         args,
		CommandLine:  agent.FormatCommand(exeName, args),
		RPCParams:    rpcParams,
		EnvKeys:      agent.EnvKeys(cfg.Env),
		Mode:         mode,
	}
	if err != nil {
		preview.Error = err.Error()
	}
	return preview
}

func (a *Adapter) Probe(ctx context.Context) agent.Info {
	return a.ProbeWith(ctx, domain.RuntimeConfig{Executable: a.Executable})
}

func (a *Adapter) ProbeWith(parent context.Context, cfg domain.RuntimeConfig) agent.Info {
	ctx, cancel := context.WithTimeout(parent, 15*time.Second)
	defer cancel()

	preview := a.Preview(domain.Thread{Runtime: "dim"}, cfg)
	info := agent.Info{
		Name:         "DimAgent",
		Capabilities: dimCapabilities(),
		Commands:     agent.DiscoverRuntimeCommands("dim", "", nil),
		Launch:       &preview,
	}

	res, err := resolveDimExecutable(firstNonEmpty(cfg.Executable, a.Executable))
	if err != nil && a.EndpointOverride == "" {
		info.Diagnostic = "DimAgent CLI executable was not found: " + agent.SafeText(err.Error(), 240)
		return info
	}
	if res.DisplayPath != "" {
		info.Path = res.DisplayPath
	}

	var (
		verErr      error
		latestVer   string
		updateAvail bool
		metaWg      sync.WaitGroup
	)
	metaWg.Go(func() {
		if res.Path != "" {
			verErr = verifyDimBinary(ctx, &res)
		}
		latestVer, updateAvail = agent.CheckLatestVersion(ctx, "dim", res.Version)
	})

	rpc, _, rpcErr := a.manager.connect(ctx, res, cfg.Env, a.EndpointOverride)
	metaWg.Wait()

	info.Version = res.Version
	info.LatestVersion = latestVer
	info.UpdateAvailable = updateAvail

	if verErr != nil && rpcErr != nil {
		info.Diagnostic = agent.SafeText(verErr.Error(), 320)
		return info
	}
	info.Available = true

	if rpc != nil {
		models, modelErr := queryAllSelectableModels(ctx, rpc)
		if modelErr == nil {
			info.Models = models
		} else if info.Diagnostic == "" {
			info.Diagnostic = agent.SafeText(modelErr.Error(), 240)
		}
		if agent.AllowQuotaProbe(ctx) {
			acc, quota := queryAccountAndQuota(ctx, rpc)
			info.Account = acc
			info.Quota = quota
		} else if acc := queryAccountStatusOnly(ctx, rpc); acc != nil {
			info.Account = acc
		}
		if info.Account == nil || !info.Account.LoggedIn {
			info.Models = nil
		}
	} else if rpcErr != nil {
		info.Diagnostic = "DimAppServer probe deferred: " + agent.SafeText(rpcErr.Error(), 240)
	}
	return info
}

func (a *Adapter) ProbeQuota(parent context.Context, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	ctx, cancel := context.WithTimeout(parent, 15*time.Second)
	defer cancel()

	res, err := resolveDimExecutable(firstNonEmpty(cfg.Executable, a.Executable))
	if err != nil && a.EndpointOverride == "" {
		return nil, nil
	}
	rpc, _, err := a.manager.connect(ctx, res, cfg.Env, a.EndpointOverride)
	if err != nil || rpc == nil {
		return nil, nil
	}
	return queryAccountAndQuota(ctx, rpc)
}

func queryAllSelectableModels(ctx context.Context, rpc *rpcClient) ([]domain.ModelInfo, error) {
	var all []domain.ModelInfo
	var after *modelIDWire
	for page := 0; page < 16; page++ {
		params := modelQueryParamsWire{
			SelectableOnly: true,
			Limit:          128,
			After:          after,
		}
		var res modelPageWire
		if err := rpc.Call(ctx, "provider.models.query", params, &res); err != nil {
			return nil, err
		}
		for _, row := range res.Models {
			if row.Disabled || row.Model.UnavailableReason != "" {
				continue
			}
			fullID := row.Model.ID
			if row.ProviderID != "" {
				fullID = row.ProviderID + "/" + row.Model.ID
			}
			name := strings.TrimSpace(row.Model.Name)
			if name == "" {
				name = row.Model.ID
			}
			if row.ProviderName != "" && !strings.Contains(strings.ToLower(name), strings.ToLower(row.ProviderName)) {
				name = row.ProviderName + " · " + name
			}
			m := domain.ModelInfo{
				ID:          fullID,
				Name:        name,
				Description: strings.TrimSpace(row.Model.Capabilities.DescriptionFallback(row.Model.Metadata)),
			}
			if row.Model.Capabilities.ContextWindow != nil && *row.Model.Capabilities.ContextWindow > 0 {
				m.ContextWindow = &domain.ContextWindowInfo{
					Default: int64(*row.Model.Capabilities.ContextWindow),
					Max:     int64(*row.Model.Capabilities.ContextWindow),
				}
			}
			if row.Model.Metadata != nil && row.Model.Metadata.Reasoning != nil && row.Model.Metadata.Reasoning.Supported {
				m.Efforts = mapDimEfforts(row.Model.Metadata.Reasoning.EffortOptions)
			} else if row.Model.Capabilities.Reasoning {
				m.Efforts = domain.SupportedEfforts("dim")
			}
			if pref := domain.NormalizeEffortLevel(domain.EffortLevel(row.Preferences.ReasoningEffort)); pref != domain.EffortDefault {
				m.DefaultEffort = pref
			}
			if row.Model.Metadata != nil && row.Model.Metadata.ServiceTier != nil && row.Model.Metadata.ServiceTier.Supported {
				m.ServiceTiers, m.DefaultServiceTier = mapDimServiceTiers(row.Model.Metadata.ServiceTier, row.Preferences.ServiceTier)
			}
			all = append(all, m)
		}
		if res.Next == nil || res.Next.ModelID == "" {
			break
		}
		after = res.Next
	}
	return all, nil
}

func (c catalogCapabilitiesWire) DescriptionFallback(meta *modelMetadataWire) string {
	if meta != nil {
		return meta.Description
	}
	return ""
}

func mapDimEfforts(opts []string) []domain.EffortLevel {
	if len(opts) == 0 {
		return nil
	}
	seen := make(map[domain.EffortLevel]bool, len(opts)+1)
	out := []domain.EffortLevel{domain.EffortDefault}
	seen[domain.EffortDefault] = true
	for _, raw := range opts {
		norm := domain.NormalizeEffortLevel(domain.EffortLevel(raw))
		if norm == domain.EffortDefault || seen[norm] {
			continue
		}
		seen[norm] = true
		out = append(out, norm)
	}
	if len(out) <= 1 {
		return nil
	}
	return out
}

func mapDimServiceTiers(meta *modelServiceTierWire, prefTier string) ([]domain.ServiceTierOption, domain.ServiceTier) {
	if meta == nil || !meta.Supported {
		return nil, domain.TierDefault
	}
	seen := make(map[domain.ServiceTier]bool, 4)
	var extra []domain.ServiceTierOption
	for _, raw := range meta.Options {
		t := domain.NormalizeServiceTier(domain.ServiceTier(raw))
		if t == domain.TierDefault || t == domain.TierStandard || seen[t] {
			continue
		}
		seen[t] = true
		name := "Fast"
		if t == domain.TierUltrafast {
			name = "Ultrafast"
		}
		extra = append(extra, domain.ServiceTierOption{Tier: t, Name: name})
	}
	if len(extra) == 0 {
		return nil, domain.TierDefault
	}
	tiers := append([]domain.ServiceTierOption{{Tier: domain.TierStandard, Name: "Standard"}}, extra...)
	defTier := domain.TierStandard
	for _, cand := range []string{prefTier, meta.Default} {
		if norm := domain.NormalizeServiceTier(domain.ServiceTier(cand)); norm != domain.TierDefault {
			for _, opt := range tiers {
				if opt.Tier == norm {
					defTier = norm
					return tiers, defTier
				}
			}
		}
	}
	return tiers, defTier
}

func isDimNativeAccountProvider(id string) bool {
	low := strings.ToLower(strings.TrimSpace(id))
	return low == "dim" || strings.HasPrefix(low, "dimcode") || strings.HasPrefix(low, "dim-")
}

func sortDimAccountProviders(providers []accountProviderDescriptorWire) {
	sort.SliceStable(providers, func(i, j int) bool {
		iDim := isDimNativeAccountProvider(providers[i].ProviderID)
		jDim := isDimNativeAccountProvider(providers[j].ProviderID)
		if iDim != jDim {
			return iDim
		}
		return providers[i].ProviderID < providers[j].ProviderID
	})
}

// queryAccountStatusOnly checks local session login state via `account.status`
// without triggering a network `account.usage` call during non-quota probes.
func queryAccountStatusOnly(ctx context.Context, rpc *rpcClient) *agent.AccountInfo {
	var providers []accountProviderDescriptorWire
	if err := rpc.Call(ctx, "account.providers", struct{}{}, &providers); err != nil {
		return nil
	}
	if len(providers) == 0 {
		return &agent.AccountInfo{LoggedIn: false}
	}
	sortDimAccountProviders(providers)
	for _, prov := range providers {
		var status accountSnapshotWire
		if err := rpc.Call(ctx, "account.status", providerTargetParamsWire{ProviderID: prov.ProviderID}, &status); err != nil {
			continue
		}
		if status.Account == nil {
			continue
		}
		return &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: "oauth",
			Email:      strings.TrimSpace(status.Account.Email),
			Workspace:  firstNonEmpty(status.Account.Name, status.Account.Subject),
		}
	}
	return &agent.AccountInfo{LoggedIn: false}
}

func queryAccountAndQuota(ctx context.Context, rpc *rpcClient) (*agent.AccountInfo, *agent.QuotaInfo) {
	var providers []accountProviderDescriptorWire
	if err := rpc.Call(ctx, "account.providers", struct{}{}, &providers); err != nil {
		return nil, nil
	}
	if len(providers) == 0 {
		return &agent.AccountInfo{LoggedIn: false}, nil
	}

	sortDimAccountProviders(providers)

	var primaryAcc *agent.AccountInfo
	quota := &agent.QuotaInfo{UpdatedAt: time.Now().Unix()}

	for _, prov := range providers {
		var status accountSnapshotWire
		if err := rpc.Call(ctx, "account.status", providerTargetParamsWire{ProviderID: prov.ProviderID}, &status); err != nil {
			continue
		}
		if status.Account == nil {
			continue
		}
		group := firstNonEmpty(prov.DisplayName, prov.ProviderID)

		var usage accountUsageWire
		usageErr := rpc.Call(ctx, "account.usage", providerTargetParamsWire{ProviderID: prov.ProviderID}, &usage)

		if primaryAcc == nil {
			planName := ""
			if usageErr == nil && usage.Plan != nil {
				planName = strings.TrimSpace(usage.Plan.Name)
			}
			primaryAcc = &agent.AccountInfo{
				LoggedIn:   true,
				AuthMethod: "oauth",
				Email:      strings.TrimSpace(status.Account.Email),
				Plan:       firstNonEmpty(planName, group),
				Workspace:  firstNonEmpty(status.Account.Name, status.Account.Subject),
			}
		}

		if usageErr != nil {
			continue
		}
		if usage.Credits != nil {
			if usage.Credits.Unlimited != nil && *usage.Credits.Unlimited {
				quota.Unlimited = true
			}
			if usage.Credits.RemainingUnits != nil && quota.Credits == "" {
				quota.Credits = agent.FormatCredits(strconv.FormatUint(*usage.Credits.RemainingUnits, 10))
			}
			if usage.Credits.TotalUnits != nil && *usage.Credits.TotalUnits > 0 && usage.Credits.UsedUnits != nil {
				pct := clampPercent(float64(*usage.Credits.UsedUnits) / float64(*usage.Credits.TotalUnits) * 100)
				quota.Buckets = append(quota.Buckets, agent.QuotaBucket{
					ID:          prov.ProviderID + ":credits",
					Group:       group,
					Label:       "Credits",
					UsedPercent: pct,
					ResetsAt:    parseRFC3339Unix(usage.Credits.ResetsAt),
				})
			}
		}
		for _, w := range usage.Windows {
			var pct float64
			if w.TokenCap > 0 {
				pct = clampPercent(float64(w.TokenUsed) / float64(w.TokenCap) * 100)
			}
			quota.Buckets = append(quota.Buckets, agent.QuotaBucket{
				ID:            fmt.Sprintf("%s:window:%dh", prov.ProviderID, w.DurationHours),
				Group:         group,
				Label:         formatWindowHours(w.DurationHours),
				UsedPercent:   pct,
				ResetsAt:      parseRFC3339Unix(w.ExpiresAt),
				WindowMinutes: int(w.DurationHours * 60),
			})
		}
		for _, f := range usage.Features {
			if f.Allowance == nil || *f.Allowance == 0 || f.Used == nil {
				continue
			}
			pct := clampPercent(float64(*f.Used) / float64(*f.Allowance) * 100)
			quota.Buckets = append(quota.Buckets, agent.QuotaBucket{
				ID:          prov.ProviderID + ":feature:" + f.Key,
				Group:       group,
				Label:       f.Key,
				UsedPercent: pct,
				ResetsAt:    parseRFC3339Unix(f.PeriodEnd),
				Description: f.Unit,
			})
		}
	}

	if primaryAcc == nil {
		return &agent.AccountInfo{LoggedIn: false}, nil
	}
	if len(quota.Buckets) == 0 && quota.Credits == "" && !quota.Unlimited {
		quota = nil
	}
	return primaryAcc, quota
}

func formatWindowHours(hours uint64) string {
	switch hours {
	case 168:
		return "Weekly"
	case 24:
		return "24h"
	default:
		return fmt.Sprintf("%dh", hours)
	}
}

func parseRFC3339Unix(raw string) int64 {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0
	}
	t, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		t, err = time.Parse(time.RFC3339Nano, raw)
		if err != nil {
			return 0
		}
	}
	return t.Unix()
}

func clampPercent(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}
