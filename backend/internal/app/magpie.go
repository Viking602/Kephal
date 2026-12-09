package app

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

const magpieClientUserAgent = "Kephal/1.0"

// DetectMagpieParams optionally overrides the target URL/key when probing a
// local or remote/LAN Magpie gateway via `providers.detect_magpie`.
type DetectMagpieParams struct {
	BaseURL string            `json:"base_url,omitempty"`
	APIKey  string            `json:"api_key,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
}

// MagpieStatus reports read-only detection results for yetone/magpie.
type MagpieStatus struct {
	Installed  bool                      `json:"installed"`
	Running    bool                      `json:"running"`
	BaseURL    string                    `json:"base_url"`
	Source     string                    `json:"source,omitempty"` // "env" | "config" | "default" | "custom"
	Version    string                    `json:"version,omitempty"`
	LatencyMs  int64                     `json:"latency_ms,omitempty"`
	ModelCount int                       `json:"model_count,omitempty"`
	GroupCount int                       `json:"group_count,omitempty"`
	QuotaCount int                       `json:"quota_count,omitempty"`
	Models     []domain.CustomModelEntry `json:"models,omitempty"`
	Error      string                    `json:"error,omitempty"`
}

var magpieDetectClient = &http.Client{Timeout: 2000 * time.Millisecond}

func (a *App) detectLocalMagpie(ctx context.Context, p DetectMagpieParams) MagpieStatus {
	if strings.TrimSpace(p.BaseURL) != "" {
		return ProbeMagpie(ctx, p.BaseURL, "custom", false, p.APIKey, p.Headers, 6*time.Second)
	}
	st := a.probeLocalMagpieHost(ctx)
	a.magpieSyncMu.Lock()
	autoSync := a.autoMagpieSync
	a.magpieSyncMu.Unlock()
	if autoSync {
		a.applyLocalMagpieSyncStatus(ctx, st)
	}
	return st
}

const localMagpieAutoSyncCooldown = 15 * time.Second

func (a *App) probeLocalMagpieHost(ctx context.Context) MagpieStatus {
	a.magpieSyncMu.Lock()
	det := a.magpieDetector
	a.magpieSyncMu.Unlock()
	home, _ := os.UserHomeDir()
	if det != nil {
		return det(ctx, home, os.Environ())
	}
	return DetectLocalMagpie(ctx, home, os.Environ())
}

// syncLocalMagpie discovers a running local Magpie gateway and automatically registers
// or refreshes its models across all compatible agent runtimes (Codex, Claude Code, Pi, DimAgent)
// while respecting explicit user disable/removal and per-model overrides.
func (a *App) syncLocalMagpie(ctx context.Context, force bool) bool {
	if a == nil {
		return false
	}
	a.magpieSyncMu.Lock()
	if !a.autoMagpieSync {
		a.magpieSyncMu.Unlock()
		return false
	}
	if !force && !a.lastMagpieSync.IsZero() && time.Since(a.lastMagpieSync) < localMagpieAutoSyncCooldown {
		a.magpieSyncMu.Unlock()
		return false
	}
	a.lastMagpieSync = time.Now()
	det := a.magpieDetector
	a.magpieSyncMu.Unlock()

	if ctx == nil {
		ctx = context.Background()
	}
	home, _ := os.UserHomeDir()
	var st MagpieStatus
	if det != nil {
		st = det(ctx, home, os.Environ())
	} else {
		st = DetectLocalMagpie(ctx, home, os.Environ())
	}
	return a.applyLocalMagpieSyncStatus(ctx, st)
}

func (a *App) applyLocalMagpieSyncStatus(ctx context.Context, st MagpieStatus) bool {
	if !st.Running || st.Error != "" || len(st.Models) == 0 {
		return false
	}
	root := domain.MagpieBaseRootURL(st.BaseURL)
	if root == "" {
		return false
	}

	unlock, err := a.lockEntity(ctx, "settings")
	if err != nil {
		return false
	}
	defer unlock()
	prev := a.runtimeSettings()
	next := prev.Clone()

	existingIdx := -1
	for i, p := range next.ModelProviders {
		if domain.NormalizeProviderAPI(p.API) == domain.ProviderAPIMagpie &&
			strings.EqualFold(domain.MagpieBaseRootURL(p.BaseURL), root) {
			existingIdx = i
			break
		}
	}

	if existingIdx >= 0 {
		prov := next.ModelProviders[existingIdx]
		if !prov.Enabled {
			return false
		}
		prov.Models = mergeSyncedMagpieModels(prov.API, prov.Models, st.Models)
		next.ModelProviders[existingIdx] = prov
	} else {
		if !next.IsAutoSyncLocalMagpieEnabled() {
			return false
		}
		id := nextUniqueModelProviderID(next.ModelProviders, "magpie")
		models := make([]domain.CustomModelEntry, 0, len(st.Models))
		for _, m := range st.Models {
			cp := m.Clone(domain.ProviderAPIMagpie)
			cp.Enabled = true
			models = append(models, cp)
		}
		next.ModelProviders = append(next.ModelProviders, domain.CustomModelProvider{
			ID:      id,
			Name:    "Magpie (Local Gateway)",
			API:     domain.ProviderAPIMagpie,
			BaseURL: root,
			Enabled: true,
			Agents:  domain.RuntimeIDsSupportingProviderAPI(domain.ProviderAPIMagpie),
			Models:  models,
		})
	}

	if !modelProvidersChanged(prev, next) {
		return false
	}
	clean, err := ValidateRuntimeSettings(next)
	if err != nil {
		return false
	}
	if err := SaveRuntimeSettings(a.dataDir, clean); err != nil {
		return false
	}
	a.mu.Lock()
	a.settings = clean
	a.mu.Unlock()
	unlock()

	a.evictPiRuntimePool()
	a.notifySettingsUpdated("model_providers")
	return true
}

func mergeSyncedMagpieModels(api domain.ProviderAPI, existing, discovered []domain.CustomModelEntry) []domain.CustomModelEntry {
	byID := make(map[string]domain.CustomModelEntry, len(existing))
	for _, cur := range existing {
		key := strings.ToLower(strings.TrimSpace(cur.ID))
		if key != "" {
			byID[key] = cur
		}
	}
	out := make([]domain.CustomModelEntry, 0, len(discovered))
	seen := make(map[string]bool, len(discovered))
	for _, dm := range discovered {
		key := strings.ToLower(strings.TrimSpace(dm.ID))
		if key == "" || seen[key] {
			continue
		}
		seen[key] = true
		entry := dm.Clone(api)
		if cur, ok := byID[key]; ok {
			entry.Enabled = cur.Enabled
			entry.Agents = domain.NormalizeCustomModelAgents(api, cur.Agents)
		} else {
			entry.Enabled = true
		}
		out = append(out, entry)
	}
	return out
}

func nextUniqueModelProviderID(existing []domain.CustomModelProvider, base string) string {
	used := make(map[string]bool, len(existing))
	for _, p := range existing {
		used[strings.ToLower(strings.TrimSpace(p.ID))] = true
	}
	slug := domain.SanitizeProviderSlug(base)
	if slug == "" {
		slug = "magpie"
	}
	cand := slug
	for n := 2; used[strings.ToLower(cand)]; n++ {
		cand = fmt.Sprintf("%s-%d", slug, n)
	}
	return cand
}

func (a *App) notifySettingsUpdated(source string) {
	if a == nil || a.db == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = a.db.EmitEvent(ctx, "SettingsUpdated", source)
}

// ResolveLocalMagpieConfig inspects MAGPIE_ADDR and ~/.config/magpie (or
// $XDG_CONFIG_HOME/magpie) strictly read-only to find Magpie's local gateway URL.
func ResolveLocalMagpieConfig(homeDir string, env []string) (baseURL, source string, configFound bool) {
	cfgDir := resolveMagpieConfigDir(homeDir, env)
	if cfgDir != "" {
		for _, fname := range []string{"settings.json", "providers.json", "logins.json"} {
			if fi, err := os.Stat(filepath.Join(cfgDir, fname)); err == nil && !fi.IsDir() {
				configFound = true
				break
			}
		}
	}

	if addr := strings.TrimSpace(lookupEnvSlice(env, "MAGPIE_ADDR")); addr != "" {
		return normalizeMagpieListenAddr(addr), "env", true
	}

	if cfgDir != "" {
		if raw, err := os.ReadFile(filepath.Join(cfgDir, "settings.json")); err == nil {
			var cfg struct {
				Port int `json:"port"`
			}
			if json.Unmarshal(raw, &cfg) == nil && cfg.Port >= 1024 && cfg.Port <= 65535 {
				return fmt.Sprintf("http://127.0.0.1:%d", cfg.Port), "config", true
			}
		}
	}

	return "http://127.0.0.1:3425", "default", configFound
}

// DetectLocalMagpie performs a fast read-only probe of a local Magpie gateway's
// configuration directory, `/api/hello` identity endpoint, `/v1/models` catalog,
// and cached `/v1/magpie/quotas?kept=1` summary.
func DetectLocalMagpie(ctx context.Context, homeDir string, env []string) MagpieStatus {
	baseURL, source, configFound := ResolveLocalMagpieConfig(homeDir, env)
	return ProbeMagpie(ctx, baseURL, source, configFound, "", nil, 1500*time.Millisecond)
}

// ProbeMagpie probes a local or remote yetone/magpie gateway strictly read-only.
func ProbeMagpie(ctx context.Context, rawBaseURL, source string, configFound bool, rawAPIKey string, headers map[string]string, timeout time.Duration) MagpieStatus {
	if timeout <= 0 {
		timeout = 2 * time.Second
	}
	baseURL := normalizeMagpieListenAddr(rawBaseURL)
	status := MagpieStatus{
		Installed: configFound,
		BaseURL:   baseURL,
		Source:    source,
	}
	if baseURL == "" {
		status.Error = "Magpie gateway URL is required."
		return status
	}

	started := time.Now()
	probeCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	resolvedKey := agent.ResolveAPIKeyRef(rawAPIKey, os.Environ())
	authToken := domain.ResolveMagpieAuthToken(resolvedKey, "kephal")

	client := magpieDetectClient
	if timeout > client.Timeout {
		client = &http.Client{Timeout: timeout}
	}

	// 1. Probe GET /api/hello per yetone/magpie docs/integrating.md to positively
	// identify Magpie and capture its version. Older builds without /api/hello fall
	// through gracefully to /v1/models.
	helloConfirmed := false
	if version, ok := probeMagpieHello(probeCtx, client, baseURL, authToken, headers); ok {
		helloConfirmed = true
		status.Installed = true
		status.Running = true
		status.Version = version
	}

	// 2. Fetch GET /v1/models to discover enabled models and routing groups.
	req, err := http.NewRequestWithContext(probeCtx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/v1/models", nil)
	if err != nil {
		status.Error = err.Error()
		status.LatencyMs = max(int64(1), time.Since(started).Milliseconds())
		return status
	}
	applyMagpieRequestHeaders(req, authToken, headers)

	resp, err := client.Do(req)
	if err != nil {
		status.LatencyMs = max(int64(1), time.Since(started).Milliseconds())
		status.Error = err.Error()
		return status
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	status.LatencyMs = max(int64(1), time.Since(started).Milliseconds())
	if err != nil {
		status.Error = err.Error()
		return status
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg := strings.TrimSpace(string(body))
		if len(msg) > 200 {
			msg = msg[:200] + "…"
		}
		if msg != "" {
			status.Error = fmt.Sprintf("HTTP %d: %s", resp.StatusCode, msg)
		} else {
			status.Error = fmt.Sprintf("HTTP %d", resp.StatusCode)
		}
		// Keep Running=false when auth fails so users clearly see key errors on LAN/remote gateways.
		if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
			status.Running = false
		}
		return status
	}

	var envelope struct {
		Object string `json:"object"`
		Data   []struct {
			ID          string `json:"id"`
			Object      string `json:"object"`
			MagpieLabel string `json:"magpie_label"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil || envelope.Data == nil {
		status.Error = "unexpected /v1/models payload"
		return status
	}
	if !helloConfirmed && !configFound && !strings.EqualFold(strings.TrimSpace(envelope.Object), "list") {
		looksLikeGateway := false
		for _, item := range envelope.Data {
			if strings.EqualFold(strings.TrimSpace(item.Object), "model") ||
				strings.TrimSpace(item.MagpieLabel) != "" ||
				strings.TrimSpace(item.ID) != "" {
				looksLikeGateway = true
				break
			}
		}
		if !looksLikeGateway {
			status.Error = "endpoint does not match Magpie /v1/models schema"
			return status
		}
	}

	models, err := parseFetchedModels(domain.ProviderAPIMagpie, body)
	if err != nil {
		status.Error = err.Error()
		return status
	}
	groups := 0
	for _, m := range models {
		if m.IsRoutingGroup() {
			groups++
		}
	}
	status.Installed = true
	status.Running = true
	status.Models = models
	status.ModelCount = len(models)
	status.GroupCount = groups

	// 3. Best-effort cached quota snapshot (`?kept=1` triggers zero upstream calls).
	if quotaCount := probeMagpieCachedQuotaCount(probeCtx, client, baseURL, authToken, headers); quotaCount > 0 {
		status.QuotaCount = quotaCount
	}
	return status
}

func probeMagpieHello(ctx context.Context, client *http.Client, baseURL, authToken string, headers map[string]string) (version string, ok bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/api/hello", nil)
	if err != nil {
		return "", false
	}
	applyMagpieRequestHeaders(req, authToken, headers)
	resp, err := client.Do(req)
	if err != nil {
		return "", false
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", false
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return "", false
	}
	var doc struct {
		Name    string `json:"name"`
		Version string `json:"version"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return "", false
	}
	if !strings.EqualFold(strings.TrimSpace(doc.Name), "magpie") {
		return "", false
	}
	return strings.TrimSpace(doc.Version), true
}

func probeMagpieCachedQuotaCount(ctx context.Context, client *http.Client, baseURL, authToken string, headers map[string]string) int {
	qCtx, cancel := context.WithTimeout(ctx, 800*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(qCtx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/v1/magpie/quotas?kept=1", nil)
	if err != nil {
		return 0
	}
	applyMagpieRequestHeaders(req, authToken, headers)
	resp, err := client.Do(req)
	if err != nil {
		return 0
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return 0
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return 0
	}
	var doc struct {
		Data []json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return 0
	}
	return len(doc.Data)
}

func applyMagpieRequestHeaders(req *http.Request, authToken string, extra map[string]string) {
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", magpieClientUserAgent)
	if strings.TrimSpace(authToken) != "" {
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(authToken))
	}
	for k, v := range extra {
		kk := strings.TrimSpace(k)
		vv := strings.TrimSpace(v)
		if kk != "" && vv != "" {
			req.Header.Set(kk, vv)
		}
	}
}

func resolveMagpieConfigDir(homeDir string, env []string) string {
	if xdg := strings.TrimSpace(lookupEnvSlice(env, "XDG_CONFIG_HOME")); filepath.IsAbs(xdg) {
		return filepath.Join(xdg, "magpie")
	}
	home := strings.TrimSpace(homeDir)
	if home == "" {
		home = strings.TrimSpace(lookupEnvSlice(env, "HOME"))
	}
	if home == "" {
		home = strings.TrimSpace(lookupEnvSlice(env, "USERPROFILE"))
	}
	if home == "" {
		return ""
	}
	return filepath.Join(home, ".config", "magpie")
}

func normalizeMagpieListenAddr(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	low := strings.ToLower(s)
	hasScheme := strings.HasPrefix(low, "http://") || strings.HasPrefix(low, "https://")
	if !hasScheme {
		s = "http://" + s
	}
	if strings.HasPrefix(strings.ToLower(s), "http://:") {
		s = "http://127.0.0.1:" + strings.TrimPrefix(s[len("http://"):], ":")
	} else if strings.HasPrefix(strings.ToLower(s), "https://:") {
		s = "https://127.0.0.1:" + strings.TrimPrefix(s[len("https://"):], ":")
	}
	s = strings.Replace(s, "://0.0.0.0:", "://127.0.0.1:", 1)
	if root := domain.MagpieBaseRootURL(s); root != "" {
		return root
	}
	return strings.TrimRight(s, "/")
}

func lookupEnvSlice(env []string, key string) string {
	for i := len(env) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(env[i], "=")
		if ok && strings.EqualFold(strings.TrimSpace(k), key) {
			return v
		}
	}
	return ""
}
