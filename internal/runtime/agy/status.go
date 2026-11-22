package agy

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
)

// ProbeStatus runs `agy --print /usage --output-format json` (zero LLM turns / zero tokens)
// to retrieve live per-model-group quota buckets and logged-in account status.
func (Codec) ProbeStatus(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	probeCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	args := append(append([]string(nil), resolved.PrefixArgs...),
		"--print", "/usage", "--output-format", "json",
	)
	cmd := exec.CommandContext(probeCtx, resolved.Path, args...)
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		cmd.Dir = home
	}
	cmd.Env = agyEnv(cfg.Env)
	platform.Hide(cmd)

	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	_ = cmd.Run()

	acc, quota := parseAGYUsageJSON(stdout.Bytes())
	if acc != nil {
		enrichAGYAccountFromSettings(acc)
	}
	return acc, quota
}

func parseAGYUsageJSON(raw []byte) (*agent.AccountInfo, *agent.QuotaInfo) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, nil
	}
	if idx := bytes.IndexByte(trimmed, '{'); idx > 0 {
		trimmed = trimmed[idx:]
	}
	var resp struct {
		Status  string `json:"status"`
		Command *struct {
			Name string `json:"name"`
			Data struct {
				Description string `json:"description"`
				Credits     string `json:"credits"`
				Groups      []struct {
					Name        string `json:"name"`
					Description string `json:"description"`
					Buckets     []struct {
						ID                string   `json:"id"`
						Name              string   `json:"name"`
						Description       string   `json:"description"`
						Window            string   `json:"window"`
						RemainingFraction *float64 `json:"remaining_fraction"`
						UsedFraction      *float64 `json:"used_fraction"`
						ResetTime         string   `json:"reset_time"`
					} `json:"buckets"`
				} `json:"groups"`
			} `json:"data"`
		} `json:"command"`
	}
	if json.Unmarshal(trimmed, &resp) != nil || resp.Command == nil {
		return nil, nil
	}
	if !strings.EqualFold(resp.Status, "SUCCESS") && len(resp.Command.Data.Groups) == 0 {
		return nil, nil
	}

	quota := &agent.QuotaInfo{
		Credits:   agent.FormatCredits(resp.Command.Data.Credits),
		UpdatedAt: time.Now().Unix(),
	}
	for _, g := range resp.Command.Data.Groups {
		groupName := strings.TrimSpace(g.Name)
		groupBuckets := make([]agent.QuotaBucket, 0, len(g.Buckets))
		for _, b := range g.Buckets {
			var usedPct float64
			switch {
			case b.RemainingFraction != nil:
				usedPct = (1.0 - *b.RemainingFraction) * 100.0
			case b.UsedFraction != nil:
				usedPct = (*b.UsedFraction) * 100.0
			default:
				continue
			}
			if usedPct < 0 {
				usedPct = 0
			}
			if usedPct > 100 {
				usedPct = 100
			}
			label, mins := normalizeAGYWindow(b.Window, b.Name)
			var resetsAt int64
			if ts, err := time.Parse(time.RFC3339, strings.TrimSpace(b.ResetTime)); err == nil {
				resetsAt = ts.Unix()
			}
			groupBuckets = append(groupBuckets, agent.QuotaBucket{
				ID:            strings.TrimSpace(b.ID),
				Group:         groupName,
				Label:         label,
				UsedPercent:   usedPct,
				ResetsAt:      resetsAt,
				WindowMinutes: mins,
				Description:   strings.TrimSpace(b.Description),
			})
		}
		// Place shorter rolling windows (5h) ahead of longer windows (weekly) for clean scanning.
		sort.SliceStable(groupBuckets, func(i, j int) bool {
			if groupBuckets[i].WindowMinutes == 0 || groupBuckets[j].WindowMinutes == 0 {
				return false
			}
			return groupBuckets[i].WindowMinutes < groupBuckets[j].WindowMinutes
		})
		quota.Buckets = append(quota.Buckets, groupBuckets...)
	}

	if len(quota.Buckets) == 0 && quota.Credits == "" {
		return nil, nil
	}
	acc := &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: "google",
	}
	return acc, quota
}

func normalizeAGYWindow(window, name string) (string, int) {
	w := strings.ToLower(strings.TrimSpace(window))
	n := strings.ToLower(strings.TrimSpace(name))
	switch {
	case w == "5h" || strings.Contains(n, "five hour") || strings.Contains(n, "5-hour"):
		return "5h", 300
	case w == "weekly" || w == "7d" || strings.Contains(n, "weekly"):
		return "7d", 10080
	case w == "daily" || w == "24h" || strings.Contains(n, "daily"):
		return "24h", 1440
	case w != "":
		return w, 0
	case name != "":
		return strings.TrimSpace(name), 0
	default:
		return "Quota", 0
	}
}

func enrichAGYAccountFromSettings(acc *agent.AccountInfo) {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return
	}
	b, err := os.ReadFile(filepath.Join(home, ".gemini", "antigravity-cli", "settings.json"))
	if err != nil {
		return
	}
	var cfg struct {
		AuthType string `json:"authType"`
		Email    string `json:"email"`
		Tier     string `json:"tier"`
	}
	if json.Unmarshal(b, &cfg) != nil {
		return
	}
	if strings.TrimSpace(cfg.AuthType) != "" {
		acc.AuthMethod = strings.TrimSpace(cfg.AuthType)
	}
	if strings.TrimSpace(cfg.Email) != "" && acc.Email == "" {
		acc.Email = strings.TrimSpace(cfg.Email)
	}
	if strings.TrimSpace(cfg.Tier) != "" && acc.Plan == "" {
		acc.Plan = strings.TrimSpace(cfg.Tier)
	}
}
