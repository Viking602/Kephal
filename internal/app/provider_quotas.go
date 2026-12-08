package app

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

// ProviderQuotaKind classifies the usage telemetry returned by a custom model provider.
type ProviderQuotaKind string

const (
	// ProviderQuotaKindBuckets indicates time-windowed subscription or key-limit quotas
	// (e.g. OpenCode Go 5h/7d/30d windows, OpenRouter key limit, MiniMax Coding Plan).
	ProviderQuotaKindBuckets ProviderQuotaKind = "buckets"
	// ProviderQuotaKindBalance indicates a pay-as-you-go account balance or spend ledger
	// (e.g. DeepSeek balance, SiliconFlow balance, Moonshot balance, OpenRouter unlimited spend).
	ProviderQuotaKindBalance ProviderQuotaKind = "balance"
)

// ProviderQuotaInfo holds live quota or account balance telemetry fetched for one CustomModelProvider.
type ProviderQuotaInfo struct {
	ProviderID    string            `json:"provider_id"`
	ProviderName  string            `json:"provider_name"`
	Kind          ProviderQuotaKind `json:"kind,omitempty"`
	Plan          string            `json:"plan,omitempty"`
	Quota         *agent.QuotaInfo  `json:"quota,omitempty"`
	Balance       string            `json:"balance,omitempty"`
	BalanceSub    string            `json:"balance_sub,omitempty"`
	BalanceStatus string            `json:"balance_status,omitempty"` // "ok", "low", "empty"
	Error         string            `json:"error,omitempty"`
	UpdatedAt     int64             `json:"updated_at,omitempty"`
}

// ProviderQuotasParams parameterizes the `providers.quotas` RPC.
type ProviderQuotasParams struct {
	Force bool `json:"force,omitempty"`
}

// ProviderQuotasResult is returned by the `providers.quotas` RPC.
type ProviderQuotasResult struct {
	Providers map[string]ProviderQuotaInfo `json:"providers,omitempty"`
	UpdatedAt int64                        `json:"updated_at,omitempty"`
}

const providerQuotaCacheTTL = 60 * time.Second

var providerQuotaClient = &http.Client{Timeout: 8 * time.Second}

func (a *App) invalidateProviderQuotaCache() {
	a.provQuotaMu.Lock()
	a.provQuotaCache = nil
	a.provQuotaHash = ""
	a.provQuotaAt = time.Time{}
	a.provQuotaMu.Unlock()
}

func (a *App) fetchProviderQuotas(ctx context.Context, p ProviderQuotasParams) ProviderQuotasResult {
	settings := a.runtimeSettings()
	providers := settings.ModelProviders
	cfgHash := a.providerQuotaConfigHash(providers)

	a.provQuotaMu.Lock()
	if !p.Force && a.provQuotaCache != nil && a.provQuotaHash == cfgHash && time.Since(a.provQuotaAt) < providerQuotaCacheTTL {
		out := cloneProviderQuotaMap(a.provQuotaCache)
		ts := a.provQuotaAt.Unix()
		a.provQuotaMu.Unlock()
		return ProviderQuotasResult{Providers: out, UpdatedAt: ts}
	}
	prevCache := cloneProviderQuotaMap(a.provQuotaCache)
	a.provQuotaMu.Unlock()

	env := os.Environ()
	fetched := make(map[string]ProviderQuotaInfo)
	var mu sync.Mutex
	var wg sync.WaitGroup

	for _, prov := range providers {
		if !prov.Enabled {
			continue
		}
		adapter := detectProviderQuotaAdapter(prov)
		if adapter == "" {
			continue
		}
		cp := prov.Clone()
		wg.Go(func() {
			var (
				info ProviderQuotaInfo
				ok   bool
			)
			if cp.UsesOAuth() && adapter == "opencode-go" {
				info, ok = a.fetchOpenCodeGoOAuthQuota(ctx, cp)
			} else {
				info, ok = FetchCustomProviderQuota(ctx, cp, env)
			}
			if !ok {
				return
			}
			mu.Lock()
			// If a non-forced refresh failed transiently and we already have a cached good sample, keep it.
			if !p.Force && info.Error != "" {
				if prev, had := prevCache[cp.ID]; had && prev.Error == "" && (prev.Quota != nil || prev.Balance != "") {
					fetched[cp.ID] = prev
					mu.Unlock()
					return
				}
			}
			fetched[cp.ID] = info
			mu.Unlock()
		})
	}
	wg.Wait()

	now := time.Now()
	a.provQuotaMu.Lock()
	a.provQuotaCache = cloneProviderQuotaMap(fetched)
	a.provQuotaHash = cfgHash
	a.provQuotaAt = now
	a.provQuotaMu.Unlock()

	return ProviderQuotasResult{
		Providers: fetched,
		UpdatedAt: now.Unix(),
	}
}

func cloneProviderQuotaMap(src map[string]ProviderQuotaInfo) map[string]ProviderQuotaInfo {
	if len(src) == 0 {
		return nil
	}
	dst := make(map[string]ProviderQuotaInfo, len(src))
	for k, v := range src {
		cp := v
		if v.Quota != nil {
			q := *v.Quota
			if len(v.Quota.Buckets) > 0 {
				q.Buckets = append([]agent.QuotaBucket(nil), v.Quota.Buckets...)
			}
			cp.Quota = &q
		}
		dst[k] = cp
	}
	return dst
}

func (a *App) providerQuotaConfigHash(providers []domain.CustomModelProvider) string {
	return providerQuotaConfigHashWithOAuth(providers, a.openCodeOAuth)
}

func providerQuotaConfigHash(providers []domain.CustomModelProvider) string {
	return providerQuotaConfigHashWithOAuth(providers, nil)
}

func providerQuotaConfigHashWithOAuth(providers []domain.CustomModelProvider, oauth *openCodeOAuthManager) string {
	h := sha256.New()
	for _, p := range providers {
		if !p.Enabled {
			continue
		}
		_, _ = io.WriteString(h, p.ID+"\x00"+p.Name+"\x00"+string(p.API)+"\x00"+p.BaseURL+"\x00"+string(p.AuthMode)+"\x00"+p.APIKey+"\x00")
		if p.UsesOAuth() && oauth != nil {
			_, _ = io.WriteString(h, "oauth:"+oauth.ConfigFingerprint(p.ID)+"\x00")
		}
		if len(p.Headers) > 0 {
			keys := make([]string, 0, len(p.Headers))
			for k := range p.Headers {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			for _, k := range keys {
				_, _ = io.WriteString(h, k+"="+p.Headers[k]+"\x00")
			}
		}
	}
	return hex.EncodeToString(h.Sum(nil))
}

func detectProviderQuotaAdapter(p domain.CustomModelProvider) string {
	baseURL := strings.TrimSpace(p.BaseURL)
	if baseURL == "" {
		return ""
	}
	u, err := url.Parse(baseURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return ""
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	pathLow := strings.ToLower(strings.TrimSpace(u.Path))
	idLow := strings.ToLower(strings.TrimSpace(p.ID))
	localTest := isLocalQuotaTestHost(host)

	if domain.IsOpenCodeGoURL(baseURL) || strings.HasPrefix(pathLow, "/inference/go") || strings.HasPrefix(pathLow, "/zen/go") {
		return "opencode-go"
	}
	if host == "openrouter.ai" || strings.HasSuffix(host, ".openrouter.ai") || (localTest && idLow == "openrouter") {
		return "openrouter"
	}
	if host == "api.deepseek.com" || strings.HasSuffix(host, ".deepseek.com") || (localTest && idLow == "deepseek") {
		return "deepseek"
	}
	if strings.HasSuffix(host, "siliconflow.cn") || strings.HasSuffix(host, "siliconflow.com") || (localTest && idLow == "siliconflow") {
		return "siliconflow"
	}
	if strings.HasSuffix(host, "moonshot.cn") || strings.HasSuffix(host, "moonshot.ai") || (localTest && (idLow == "moonshot" || idLow == "kimi")) {
		return "moonshot"
	}
	if strings.HasSuffix(host, "minimax.io") || strings.HasSuffix(host, "minimaxi.com") || (localTest && strings.HasPrefix(idLow, "minimax")) {
		return "minimax"
	}
	return ""
}

func isLocalQuotaTestHost(host string) bool {
	return host == "127.0.0.1" || host == "localhost" || host == "::1"
}

// FetchCustomProviderQuota fetches live quota or balance telemetry for one configured provider.
// Returns (info, true) when the provider supports quota/balance telemetry and produced displayable
// data (or an actionable auth/plan error for subscription providers like OpenCode Go).
func FetchCustomProviderQuota(ctx context.Context, p domain.CustomModelProvider, env []string) (ProviderQuotaInfo, bool) {
	adapter := detectProviderQuotaAdapter(p)
	if adapter == "" {
		return ProviderQuotaInfo{}, false
	}
	apiKey := agent.ResolveAPIKeyRef(p.APIKey, env)
	if apiKey == "" && !hasHeaderKeyFold(p.Headers, "Authorization") {
		return ProviderQuotaInfo{}, false
	}
	reqCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()

	switch adapter {
	case "opencode-go":
		return fetchOpenCodeGoQuota(reqCtx, p, apiKey)
	case "openrouter":
		return fetchOpenRouterQuota(reqCtx, p, apiKey)
	case "deepseek":
		return fetchDeepSeekBalance(reqCtx, p, apiKey)
	case "siliconflow":
		return fetchSiliconFlowBalance(reqCtx, p, apiKey)
	case "moonshot":
		return fetchMoonshotBalance(reqCtx, p, apiKey)
	case "minimax":
		return fetchMiniMaxQuota(reqCtx, p, apiKey)
	default:
		return ProviderQuotaInfo{}, false
	}
}

func doProviderQuotaGET(ctx context.Context, endpoint, apiKey string, extraHeaders map[string]string) (int, []byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", magpieClientUserAgent)
	if apiKey != "" {
		req.Header.Set("Authorization", "Bearer "+apiKey)
	}
	for k, v := range extraHeaders {
		kk := strings.TrimSpace(k)
		if kk != "" && strings.TrimSpace(v) != "" {
			req.Header.Set(kk, strings.TrimSpace(v))
		}
	}
	resp, err := providerQuotaClient.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return resp.StatusCode, body, err
}

func providerDisplayName(p domain.CustomModelProvider) string {
	if name := strings.TrimSpace(p.Name); name != "" {
		return name
	}
	return p.ID
}

func (a *App) fetchOpenCodeGoOAuthQuota(ctx context.Context, p domain.CustomModelProvider) (ProviderQuotaInfo, bool) {
	if a.openCodeOAuth == nil {
		return ProviderQuotaInfo{}, false
	}
	st := a.openCodeOAuth.Status(p.ID)
	if !st.Connected && !st.NeedsAuth {
		return ProviderQuotaInfo{}, false
	}
	reqCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	if st.NeedsAuth {
		return ProviderQuotaInfo{
			ProviderID:   p.ID,
			ProviderName: providerDisplayName(p),
			Kind:         ProviderQuotaKindBuckets,
			Plan:         "Go",
			Error:        "OAuth sign-in required",
			UpdatedAt:    time.Now().Unix(),
		}, true
	}
	tok, orgID, err := a.openCodeOAuth.ResolveBearerToken(reqCtx, p.ID, p.BaseURL, "")
	if err != nil {
		return ProviderQuotaInfo{
			ProviderID:   p.ID,
			ProviderName: providerDisplayName(p),
			Kind:         ProviderQuotaKindBuckets,
			Plan:         "Go",
			Error:        err.Error(),
			UpdatedAt:    time.Now().Unix(),
		}, true
	}
	info, status, ok := fetchOpenCodeGoQuotaWithAuth(reqCtx, p, tok, orgID, true)
	if status == http.StatusUnauthorized {
		if refreshed, nextOrg, rerr := a.openCodeOAuth.ResolveBearerToken(reqCtx, p.ID, p.BaseURL, tok); rerr == nil && refreshed != "" {
			info, _, ok = fetchOpenCodeGoQuotaWithAuth(reqCtx, p, refreshed, nextOrg, true)
		}
	}
	return info, ok
}

// fetchOpenCodeGoQuota calls OpenCode Go's official usage endpoint:
// GET https://opencode.ai/inference/go/v1/usage
func fetchOpenCodeGoQuota(ctx context.Context, p domain.CustomModelProvider, apiKey string) (ProviderQuotaInfo, bool) {
	info, _, ok := fetchOpenCodeGoQuotaWithAuth(ctx, p, apiKey, "", false)
	return info, ok
}

func fetchOpenCodeGoQuotaWithAuth(ctx context.Context, p domain.CustomModelProvider, bearer, orgID string, isOAuth bool) (ProviderQuotaInfo, int, bool) {
	root := domain.OpenCodeGoRootURL(p.BaseURL)
	if root == "" {
		return ProviderQuotaInfo{}, 0, false
	}
	endpoint := root + "/v1/usage"
	now := time.Now().Unix()
	base := ProviderQuotaInfo{
		ProviderID:   p.ID,
		ProviderName: providerDisplayName(p),
		Kind:         ProviderQuotaKindBuckets,
		Plan:         "Go",
		UpdatedAt:    now,
	}

	headers := p.Headers
	if isOAuth {
		headers = cloneHeadersWithOrg(p.Headers, orgID)
	}
	status, body, err := doProviderQuotaGET(ctx, endpoint, bearer, headers)
	if err != nil {
		base.Error = err.Error()
		return base, 0, true
	}
	if status == http.StatusUnauthorized {
		if isOAuth {
			base.Error = "OAuth session expired"
		} else {
			base.Error = "Invalid API key"
		}
		return base, status, true
	}
	if status == http.StatusForbidden {
		base.Error = "No active Go subscription"
		return base, status, true
	}
	if status < 200 || status >= 300 {
		base.Error = fmt.Sprintf("HTTP %d", status)
		return base, status, true
	}

	type windowPayload struct {
		Status   string          `json:"status"`
		Percent  float64         `json:"percent"`
		ResetsAt json.RawMessage `json:"resetsAt"`
	}
	type usageBody struct {
		Rolling *windowPayload `json:"rolling"`
		Weekly  *windowPayload `json:"weekly"`
		Monthly *windowPayload `json:"monthly"`
	}
	var wrapper struct {
		Usage   *usageBody     `json:"usage"`
		Rolling *windowPayload `json:"rolling"`
		Weekly  *windowPayload `json:"weekly"`
		Monthly *windowPayload `json:"monthly"`
	}
	if err := json.Unmarshal(body, &wrapper); err != nil {
		base.Error = "Invalid usage response"
		return base, status, true
	}
	u := wrapper.Usage
	if u == nil {
		u = &usageBody{Rolling: wrapper.Rolling, Weekly: wrapper.Weekly, Monthly: wrapper.Monthly}
	}
	specs := []struct {
		id      string
		label   string
		winMins int
		win     *windowPayload
	}{
		{id: "rolling", label: "5h window", winMins: 300, win: u.Rolling},
		{id: "weekly", label: "Weekly", winMins: 10080, win: u.Weekly},
		{id: "monthly", label: "Monthly", winMins: 43200, win: u.Monthly},
	}
	var buckets []agent.QuotaBucket
	for _, sp := range specs {
		if sp.win == nil {
			continue
		}
		used := clampPercent(sp.win.Percent)
		resetsAt := parseQuotaTimestamp(sp.win.ResetsAt)
		desc := ""
		if st := strings.ToLower(strings.TrimSpace(sp.win.Status)); st != "" && st != "ok" {
			desc = st
		}
		buckets = append(buckets, agent.QuotaBucket{
			ID:            sp.id,
			Label:         sp.label,
			UsedPercent:   used,
			ResetsAt:      resetsAt,
			WindowMinutes: sp.winMins,
			Description:   desc,
		})
	}
	if len(buckets) == 0 {
		return ProviderQuotaInfo{}, status, false
	}
	base.Quota = &agent.QuotaInfo{
		Buckets:   buckets,
		UpdatedAt: now,
	}
	return base, status, true
}

// fetchOpenRouterQuota calls OpenRouter's key metadata endpoint:
// GET https://openrouter.ai/api/v1/key
func fetchOpenRouterQuota(ctx context.Context, p domain.CustomModelProvider, apiKey string) (ProviderQuotaInfo, bool) {
	u, err := url.Parse(strings.TrimRight(strings.TrimSpace(p.BaseURL), "/"))
	if err != nil || u.Host == "" {
		return ProviderQuotaInfo{}, false
	}
	endpoint := u.Scheme + "://" + u.Host + "/api/v1/key"
	status, body, err := doProviderQuotaGET(ctx, endpoint, apiKey, p.Headers)
	if err != nil || status < 200 || status >= 300 {
		return ProviderQuotaInfo{}, false
	}

	type keyData struct {
		Label          string   `json:"label"`
		Usage          float64  `json:"usage"`
		UsageDaily     float64  `json:"usage_daily"`
		UsageWeekly    float64  `json:"usage_weekly"`
		UsageMonthly   float64  `json:"usage_monthly"`
		Limit          *float64 `json:"limit"`
		LimitRemaining *float64 `json:"limit_remaining"`
		LimitReset     string   `json:"limit_reset"`
		IsFreeTier     bool     `json:"is_free_tier"`
	}
	var env struct {
		Data json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal(body, &env); err != nil || len(env.Data) == 0 {
		return ProviderQuotaInfo{}, false
	}
	var kd keyData
	trimmed := strings.TrimSpace(string(env.Data))
	if strings.HasPrefix(trimmed, "[") {
		var list []keyData
		if err := json.Unmarshal(env.Data, &list); err != nil || len(list) == 0 {
			return ProviderQuotaInfo{}, false
		}
		kd = list[0]
	} else {
		if err := json.Unmarshal(env.Data, &kd); err != nil {
			return ProviderQuotaInfo{}, false
		}
	}

	now := time.Now().Unix()
	plan := "Pay-as-you-go"
	if kd.IsFreeTier {
		plan = "Free"
	}

	if kd.Limit != nil && *kd.Limit > 0 {
		limit := *kd.Limit
		rem := math.Max(0, limit-kd.Usage)
		if kd.LimitRemaining != nil {
			rem = math.Max(0, *kd.LimitRemaining)
		}
		usedPct := clampPercent(((limit - rem) / limit) * 100)
		label, winMins := "Key limit", 0
		switch strings.ToLower(strings.TrimSpace(kd.LimitReset)) {
		case "daily":
			label, winMins = "Daily", 1440
		case "weekly":
			label, winMins = "Weekly", 10080
		case "monthly":
			label, winMins = "Monthly", 43200
		}
		planLabel := "API Key"
		if kd.IsFreeTier {
			planLabel = "Free"
		}
		return ProviderQuotaInfo{
			ProviderID:   p.ID,
			ProviderName: providerDisplayName(p),
			Kind:         ProviderQuotaKindBuckets,
			Plan:         planLabel,
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{{
					ID:            "key_limit",
					Label:         label,
					UsedPercent:   usedPct,
					WindowMinutes: winMins,
				}},
				Credits:   fmt.Sprintf("$%.2f / $%.2f", rem, limit),
				UpdatedAt: now,
			},
			Balance:   fmt.Sprintf("$%.2f", rem),
			UpdatedAt: now,
		}, true
	}

	balStr := fmt.Sprintf("$%.2f", kd.Usage)
	balSub := "Total spend"
	if kd.UsageMonthly > 0 {
		balStr = fmt.Sprintf("$%.2f", kd.UsageMonthly)
		balSub = fmt.Sprintf("30d · Total $%.2f", kd.Usage)
	} else if kd.UsageDaily > 0 {
		balSub = fmt.Sprintf("Today $%.2f", kd.UsageDaily)
	}
	return ProviderQuotaInfo{
		ProviderID:    p.ID,
		ProviderName:  providerDisplayName(p),
		Kind:          ProviderQuotaKindBalance,
		Plan:          plan,
		Balance:       balStr,
		BalanceSub:    balSub,
		BalanceStatus: "ok",
		UpdatedAt:     now,
	}, true
}

// fetchDeepSeekBalance queries DeepSeek's official balance API:
// GET https://api.deepseek.com/user/balance
func fetchDeepSeekBalance(ctx context.Context, p domain.CustomModelProvider, apiKey string) (ProviderQuotaInfo, bool) {
	u, err := url.Parse(strings.TrimRight(strings.TrimSpace(p.BaseURL), "/"))
	if err != nil || u.Host == "" {
		return ProviderQuotaInfo{}, false
	}
	endpoint := u.Scheme + "://" + u.Host + "/user/balance"
	status, body, err := doProviderQuotaGET(ctx, endpoint, apiKey, p.Headers)
	if err != nil || status < 200 || status >= 300 {
		return ProviderQuotaInfo{}, false
	}

	var resp struct {
		IsAvailable  bool `json:"is_available"`
		BalanceInfos []struct {
			Currency        string `json:"currency"`
			TotalBalance    string `json:"total_balance"`
			GrantedBalance  string `json:"granted_balance"`
			ToppedUpBalance string `json:"topped_up_balance"`
		} `json:"balance_infos"`
	}
	if err := json.Unmarshal(body, &resp); err != nil || len(resp.BalanceInfos) == 0 {
		return ProviderQuotaInfo{}, false
	}
	chosen := resp.BalanceInfos[0]
	for _, b := range resp.BalanceInfos {
		if val, ok := parseBalanceFloat(b.TotalBalance); ok && val > 0 {
			chosen = b
			break
		}
	}
	sym := currencySymbol(chosen.Currency, "¥")
	totalVal, _ := parseBalanceFloat(chosen.TotalBalance)
	grantedVal, _ := parseBalanceFloat(chosen.GrantedBalance)
	topUpVal, _ := parseBalanceFloat(chosen.ToppedUpBalance)

	balSub := ""
	if topUpVal > 0 && grantedVal > 0 {
		balSub = fmt.Sprintf("%s%.2f + %s%.2f", sym, topUpVal, sym, grantedVal)
	} else if grantedVal > 0 && topUpVal == 0 {
		balSub = "Granted balance"
	}
	balStatus := "ok"
	if !resp.IsAvailable || totalVal <= 0 {
		balStatus = "empty"
	} else if totalVal < 5 {
		balStatus = "low"
	}
	return ProviderQuotaInfo{
		ProviderID:    p.ID,
		ProviderName:  providerDisplayName(p),
		Kind:          ProviderQuotaKindBalance,
		Plan:          chosen.Currency,
		Balance:       fmt.Sprintf("%s%.2f", sym, totalVal),
		BalanceSub:    balSub,
		BalanceStatus: balStatus,
		UpdatedAt:     time.Now().Unix(),
	}, true
}

// fetchSiliconFlowBalance queries SiliconFlow's user info API:
// GET https://api.siliconflow.cn/v1/user/info
func fetchSiliconFlowBalance(ctx context.Context, p domain.CustomModelProvider, apiKey string) (ProviderQuotaInfo, bool) {
	u, err := url.Parse(strings.TrimRight(strings.TrimSpace(p.BaseURL), "/"))
	if err != nil || u.Host == "" {
		return ProviderQuotaInfo{}, false
	}
	endpoint := u.Scheme + "://" + u.Host + "/v1/user/info"
	status, body, err := doProviderQuotaGET(ctx, endpoint, apiKey, p.Headers)
	if err != nil || status < 200 || status >= 300 {
		return ProviderQuotaInfo{}, false
	}

	var resp struct {
		Code   int  `json:"code"`
		Status bool `json:"status"`
		Data   struct {
			TotalBalance  string `json:"totalBalance"`
			ChargeBalance string `json:"chargeBalance"`
			Balance       string `json:"balance"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		return ProviderQuotaInfo{}, false
	}
	if resp.Data.TotalBalance == "" && resp.Data.Balance == "" {
		return ProviderQuotaInfo{}, false
	}
	sym := "¥"
	if strings.HasSuffix(strings.ToLower(u.Hostname()), ".com") {
		sym = "$"
	}
	totalVal, ok := parseBalanceFloat(resp.Data.TotalBalance)
	if !ok {
		totalVal, ok = parseBalanceFloat(resp.Data.Balance)
	}
	if !ok {
		return ProviderQuotaInfo{}, false
	}
	chargeVal, _ := parseBalanceFloat(resp.Data.ChargeBalance)
	giftVal, _ := parseBalanceFloat(resp.Data.Balance)
	balSub := ""
	if chargeVal > 0 && giftVal > 0 {
		balSub = fmt.Sprintf("%s%.2f + %s%.2f", sym, chargeVal, sym, giftVal)
	}
	balStatus := "ok"
	if totalVal <= 0 {
		balStatus = "empty"
	} else if totalVal < 5 {
		balStatus = "low"
	}
	return ProviderQuotaInfo{
		ProviderID:    p.ID,
		ProviderName:  providerDisplayName(p),
		Kind:          ProviderQuotaKindBalance,
		Balance:       fmt.Sprintf("%s%.2f", sym, totalVal),
		BalanceSub:    balSub,
		BalanceStatus: balStatus,
		UpdatedAt:     time.Now().Unix(),
	}, true
}

// fetchMoonshotBalance queries Moonshot Kimi's balance API:
// GET https://api.moonshot.cn/v1/users/me/balance (or .ai)
func fetchMoonshotBalance(ctx context.Context, p domain.CustomModelProvider, apiKey string) (ProviderQuotaInfo, bool) {
	u, err := url.Parse(strings.TrimRight(strings.TrimSpace(p.BaseURL), "/"))
	if err != nil || u.Host == "" {
		return ProviderQuotaInfo{}, false
	}
	endpoint := u.Scheme + "://" + u.Host + "/v1/users/me/balance"
	status, body, err := doProviderQuotaGET(ctx, endpoint, apiKey, p.Headers)
	if err != nil || status < 200 || status >= 300 {
		return ProviderQuotaInfo{}, false
	}

	var resp struct {
		Code   int  `json:"code"`
		Status bool `json:"status"`
		Data   struct {
			AvailableBalance *float64 `json:"available_balance"`
			VoucherBalance   float64  `json:"voucher_balance"`
			CashBalance      float64  `json:"cash_balance"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &resp); err != nil || resp.Data.AvailableBalance == nil {
		return ProviderQuotaInfo{}, false
	}
	sym := "¥"
	if strings.HasSuffix(strings.ToLower(u.Hostname()), ".ai") {
		sym = "$"
	}
	avail := *resp.Data.AvailableBalance
	balSub := ""
	if resp.Data.CashBalance > 0 && resp.Data.VoucherBalance > 0 {
		balSub = fmt.Sprintf("%s%.2f + %s%.2f", sym, resp.Data.CashBalance, sym, resp.Data.VoucherBalance)
	}
	balStatus := "ok"
	if avail <= 0 {
		balStatus = "empty"
	} else if avail < 5 {
		balStatus = "low"
	}
	return ProviderQuotaInfo{
		ProviderID:    p.ID,
		ProviderName:  providerDisplayName(p),
		Kind:          ProviderQuotaKindBalance,
		Balance:       fmt.Sprintf("%s%.2f", sym, avail),
		BalanceSub:    balSub,
		BalanceStatus: balStatus,
		UpdatedAt:     time.Now().Unix(),
	}, true
}

// fetchMiniMaxQuota best-effort queries MiniMax's Coding / Token Plan remains API.
// Silently returns (_, false) for pay-as-you-go keys or endpoints requiring browser cookies.
func fetchMiniMaxQuota(ctx context.Context, p domain.CustomModelProvider, apiKey string) (ProviderQuotaInfo, bool) {
	u, err := url.Parse(strings.TrimRight(strings.TrimSpace(p.BaseURL), "/"))
	if err != nil || u.Host == "" {
		return ProviderQuotaInfo{}, false
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	var endpoint string
	switch {
	case isLocalQuotaTestHost(host):
		endpoint = u.Scheme + "://" + u.Host + "/v1/token_plan/remains"
	case strings.HasSuffix(host, "minimax.io"):
		endpoint = "https://www.minimax.io/v1/token_plan/remains"
	case strings.HasSuffix(host, "minimaxi.com"):
		endpoint = "https://api.minimaxi.com/v1/api/openplatform/coding_plan/remains"
	default:
		return ProviderQuotaInfo{}, false
	}

	status, body, err := doProviderQuotaGET(ctx, endpoint, apiKey, p.Headers)
	if err != nil || status < 200 || status >= 300 {
		return ProviderQuotaInfo{}, false
	}

	var resp struct {
		BaseResp *struct {
			StatusCode int `json:"status_code"`
		} `json:"base_resp"`
		ModelRemains []struct {
			ModelName                       string   `json:"model_name"`
			StartTime                       int64    `json:"start_time"`
			EndTime                         int64    `json:"end_time"`
			RemainsTime                     int64    `json:"remains_time"`
			CurrentIntervalTotalCount       float64  `json:"current_interval_total_count"`
			CurrentIntervalUsageCount       float64  `json:"current_interval_usage_count"`
			CurrentIntervalRemainingPercent *float64 `json:"current_interval_remaining_percent"`
		} `json:"model_remains"`
	}
	if err := json.Unmarshal(body, &resp); err != nil || len(resp.ModelRemains) == 0 {
		return ProviderQuotaInfo{}, false
	}
	if resp.BaseResp != nil && resp.BaseResp.StatusCode != 0 {
		return ProviderQuotaInfo{}, false
	}

	now := time.Now()
	// Pick the primary coding model entry (or first entry with valid quota data).
	var buckets []agent.QuotaBucket
	seen := make(map[string]bool)
	for _, mr := range resp.ModelRemains {
		var usedPct float64
		hasPct := false
		if mr.CurrentIntervalRemainingPercent != nil {
			usedPct = clampPercent(100 - *mr.CurrentIntervalRemainingPercent)
			hasPct = true
		} else if mr.CurrentIntervalTotalCount > 0 {
			// MiniMax's `current_interval_usage_count` reports remaining count in the interval.
			used := mr.CurrentIntervalTotalCount - mr.CurrentIntervalUsageCount
			usedPct = clampPercent((used / mr.CurrentIntervalTotalCount) * 100)
			hasPct = true
		}
		if !hasPct {
			continue
		}
		var resetsAt int64
		if mr.EndTime > 0 {
			resetsAt = normalizeUnixSeconds(mr.EndTime)
		} else if mr.RemainsTime > 0 {
			dur := time.Duration(mr.RemainsTime) * time.Millisecond
			if mr.RemainsTime < 86400*365 {
				// Defensive: if remains_time is in seconds rather than milliseconds (<1yr in sec).
				// Actually 5h in ms = 18_000_000 > 86400; anything > 100_000 is ms.
				if mr.RemainsTime <= 100_000 {
					dur = time.Duration(mr.RemainsTime) * time.Second
				}
			}
			resetsAt = now.Add(dur).Unix()
		}
		winMins := 300
		if mr.StartTime > 0 && mr.EndTime > mr.StartTime {
			span := normalizeUnixSeconds(mr.EndTime) - normalizeUnixSeconds(mr.StartTime)
			if span >= 60 {
				winMins = int(math.Round(float64(span) / 60.0))
			}
		}
		label := "5h window"
		if winMins >= 9000 {
			label = "Weekly"
		} else if winMins >= 1200 {
			label = "Daily"
		}
		key := fmt.Sprintf("%d:%d", winMins, resetsAt/60)
		if seen[key] {
			continue
		}
		seen[key] = true
		buckets = append(buckets, agent.QuotaBucket{
			ID:            strings.ToLower(strings.TrimSpace(mr.ModelName)),
			Label:         label,
			UsedPercent:   usedPct,
			ResetsAt:      resetsAt,
			WindowMinutes: winMins,
		})
		if len(buckets) >= 3 {
			break
		}
	}
	if len(buckets) == 0 {
		return ProviderQuotaInfo{}, false
	}
	return ProviderQuotaInfo{
		ProviderID:   p.ID,
		ProviderName: providerDisplayName(p),
		Kind:         ProviderQuotaKindBuckets,
		Plan:         "Coding Plan",
		Quota: &agent.QuotaInfo{
			Buckets:   buckets,
			UpdatedAt: now.Unix(),
		},
		UpdatedAt: now.Unix(),
	}, true
}

func clampPercent(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return 0
	}
	return math.Max(0, math.Min(100, v))
}

func parseQuotaTimestamp(raw json.RawMessage) int64 {
	s := strings.TrimSpace(string(raw))
	if s == "" || s == "null" {
		return 0
	}
	if strings.HasPrefix(s, "\"") {
		var str string
		if err := json.Unmarshal(raw, &str); err != nil {
			return 0
		}
		str = strings.TrimSpace(str)
		if str == "" {
			return 0
		}
		if t, err := time.Parse(time.RFC3339Nano, str); err == nil {
			return t.Unix()
		}
		if t, err := time.Parse(time.RFC3339, str); err == nil {
			return t.Unix()
		}
		if n, err := strconv.ParseInt(str, 10, 64); err == nil && n > 0 {
			return normalizeUnixSeconds(n)
		}
		return 0
	}
	var num float64
	if err := json.Unmarshal(raw, &num); err == nil && num > 0 {
		return normalizeUnixSeconds(int64(num))
	}
	return 0
}

func normalizeUnixSeconds(v int64) int64 {
	if v > 1_000_000_000_000 {
		return v / 1000
	}
	return v
}

func parseBalanceFloat(raw string) (float64, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return 0, false
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return 0, false
	}
	return v, true
}

func currencySymbol(currency, fallback string) string {
	switch strings.ToUpper(strings.TrimSpace(currency)) {
	case "CNY", "RMB":
		return "¥"
	case "USD":
		return "$"
	case "EUR":
		return "€"
	case "GBP":
		return "£"
	case "JPY":
		return "¥"
	default:
		if fallback != "" {
			return fallback
		}
		return currency + " "
	}
}
