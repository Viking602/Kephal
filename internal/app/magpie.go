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

	"vortex/internal/domain"
)

// MagpieStatus reports read-only local detection results for yetone/magpie.
type MagpieStatus struct {
	Installed  bool                      `json:"installed"`
	Running    bool                      `json:"running"`
	BaseURL    string                    `json:"base_url"`
	Source     string                    `json:"source,omitempty"` // "env" | "config" | "default"
	ModelCount int                       `json:"model_count,omitempty"`
	GroupCount int                       `json:"group_count,omitempty"`
	Models     []domain.CustomModelEntry `json:"models,omitempty"`
	Error      string                    `json:"error,omitempty"`
}

var magpieDetectClient = &http.Client{Timeout: 1200 * time.Millisecond}

func (a *App) detectLocalMagpie(ctx context.Context) MagpieStatus {
	home, _ := os.UserHomeDir()
	return DetectLocalMagpie(ctx, home, os.Environ())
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
// configuration directory and `/v1/models` endpoint.
func DetectLocalMagpie(ctx context.Context, homeDir string, env []string) MagpieStatus {
	baseURL, source, configFound := ResolveLocalMagpieConfig(homeDir, env)
	status := MagpieStatus{
		Installed: configFound,
		BaseURL:   baseURL,
		Source:    source,
	}

	probeCtx, cancel := context.WithTimeout(ctx, 1200*time.Millisecond)
	defer cancel()

	req, err := http.NewRequestWithContext(probeCtx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/v1/models", nil)
	if err != nil {
		status.Error = err.Error()
		return status
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Authorization", "Bearer "+domain.ResolveMagpieAuthToken("", "vortex"))

	resp, err := magpieDetectClient.Do(req)
	if err != nil {
		status.Error = err.Error()
		return status
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		status.Error = err.Error()
		return status
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		status.Error = fmt.Sprintf("HTTP %d", resp.StatusCode)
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
	if !configFound && !strings.EqualFold(strings.TrimSpace(envelope.Object), "list") {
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
		if strings.HasPrefix(strings.ToLower(strings.TrimSpace(m.ID)), "group/") {
			groups++
		}
	}
	status.Installed = true
	status.Running = true
	status.Models = models
	status.ModelCount = len(models)
	status.GroupCount = groups
	return status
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
