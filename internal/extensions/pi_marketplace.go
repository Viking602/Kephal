package extensions

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	piMarketplaceCacheTTL  = 5 * time.Minute
	piMarketplacePageLimit = 24
)

var (
	marketCacheMu sync.Mutex
	marketCache   = map[string]cachedMarketSearch{}
)

type cachedMarketSearch struct {
	result    domain.PiMarketplaceSearchResult
	fetchedAt time.Time
}

// PiMarketplaceSearchOptions controls marketplace discovery against npm `keywords:pi-package`.
type PiMarketplaceSearchOptions struct {
	Query     string
	Category  string // "" | "all" | "tools" | "skills" | "workflow" | "ui"
	Sort      string // "popular" (default) | "updated" | "relevance"
	Offset    int
	Limit     int
	Force     bool
	Installed []domain.ManagedPlugin
}

type npmSearchResponse struct {
	Total   int `json:"total"`
	Objects []struct {
		Downloads struct {
			Monthly int64 `json:"monthly"`
			Weekly  int64 `json:"weekly"`
		} `json:"downloads"`
		Updated     string  `json:"updated"`
		SearchScore float64 `json:"searchScore"`
		Package     struct {
			Name        string   `json:"name"`
			Version     string   `json:"version"`
			Description string   `json:"description"`
			Keywords    []string `json:"keywords"`
			License     string   `json:"license"`
			Date        string   `json:"date"`
			Publisher   struct {
				Username string `json:"username"`
			} `json:"publisher"`
			Links struct {
				NPM        string `json:"npm"`
				Homepage   string `json:"homepage"`
				Repository string `json:"repository"`
			} `json:"links"`
		} `json:"package"`
	} `json:"objects"`
}

func normalizeMarketCategory(cat string) string {
	switch strings.ToLower(strings.TrimSpace(cat)) {
	case "tools", "skills", "workflow", "ui":
		return strings.ToLower(strings.TrimSpace(cat))
	default:
		return "all"
	}
}

func normalizeMarketSort(sortBy string) string {
	switch strings.ToLower(strings.TrimSpace(sortBy)) {
	case "updated", "relevance":
		return strings.ToLower(strings.TrimSpace(sortBy))
	default:
		return "popular"
	}
}

func classifyPiMarketplaceCategory(name, desc string, keywords []string) string {
	bag := strings.ToLower(name + " " + desc + " " + strings.Join(keywords, " "))
	switch {
	case strings.Contains(bag, "theme") || strings.Contains(bag, "statusline") || strings.Contains(bag, "footer") ||
		strings.Contains(bag, "widget") || strings.Contains(bag, "overlay") || strings.Contains(bag, "webview") ||
		strings.Contains(bag, "keybinding"):
		return "ui"
	case strings.Contains(bag, "skill") || strings.Contains(bag, "guidance") || strings.Contains(bag, "best practices") ||
		strings.Contains(bag, "prompt") || strings.Contains(bag, "rules") || strings.Contains(bag, "review"):
		return "skills"
	case strings.Contains(bag, "subagent") || strings.Contains(bag, "workflow") || strings.Contains(bag, "safety") ||
		strings.Contains(bag, "hook") || strings.Contains(bag, "context") || strings.Contains(bag, "memory") ||
		strings.Contains(bag, "orchestrat") || strings.Contains(bag, "plan"):
		return "workflow"
	default:
		return "tools"
	}
}

func buildNPMSearchText(query, category string) string {
	parts := []string{"keywords:pi-package"}
	switch category {
	case "skills":
		parts = append(parts, "skill")
	case "workflow":
		parts = append(parts, "agent")
	case "ui":
		parts = append(parts, "ui")
	case "tools":
		parts = append(parts, "tool")
	}
	if q := strings.TrimSpace(query); q != "" {
		parts = append(parts, q)
	}
	return strings.Join(parts, " ")
}

// SearchPiMarketplace queries npm registry for Pi packages (`keywords:pi-package`),
// annotating every card with instant Kephal compatibility pre-checks and local install status.
func SearchPiMarketplace(ctx context.Context, opts PiMarketplaceSearchOptions) (domain.PiMarketplaceSearchResult, error) {
	q := strings.TrimSpace(opts.Query)
	cat := normalizeMarketCategory(opts.Category)
	sortBy := normalizeMarketSort(opts.Sort)
	offset := max(0, opts.Offset)
	limit := opts.Limit
	if limit <= 0 {
		limit = piMarketplacePageLimit
	}
	if limit > 50 {
		limit = 50
	}

	cacheKey := fmt.Sprintf("q=%s|c=%s|s=%s|o=%d|l=%d", strings.ToLower(q), cat, sortBy, offset, limit)
	if !opts.Force {
		marketCacheMu.Lock()
		if cached, ok := marketCache[cacheKey]; ok && time.Since(cached.fetchedAt) < piMarketplaceCacheTTL {
			marketCacheMu.Unlock()
			res := cached.result
			res.FromCache = true
			res.Packages = annotateInstalledMarketPackages(res.Packages, opts.Installed)
			return res, nil
		}
		marketCacheMu.Unlock()
	}

	v := url.Values{}
	v.Set("text", buildNPMSearchText(q, cat))
	v.Set("size", fmt.Sprintf("%d", limit))
	if offset > 0 {
		v.Set("from", fmt.Sprintf("%d", offset))
	}
	switch sortBy {
	case "popular":
		v.Set("popularity", "0.85")
		v.Set("quality", "0.10")
		v.Set("maintenance", "0.05")
	case "updated":
		v.Set("maintenance", "0.80")
		v.Set("popularity", "0.15")
		v.Set("quality", "0.05")
	default:
		v.Set("popularity", "0.40")
		v.Set("quality", "0.35")
		v.Set("maintenance", "0.25")
	}

	endpoint := strings.TrimRight(piRegistryBaseURL, "/") + "/-/v1/search?" + v.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return domain.PiMarketplaceSearchResult{}, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "Kephal-Pi-Marketplace/1.0")

	resp, err := piMarketHTTP.Do(req)
	if err != nil {
		return domain.PiMarketplaceSearchResult{}, fmt.Errorf("failed to reach Pi plugin marketplace (npm registry): %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return domain.PiMarketplaceSearchResult{}, fmt.Errorf("Pi plugin marketplace returned HTTP %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return domain.PiMarketplaceSearchResult{}, err
	}
	var parsed npmSearchResponse
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return domain.PiMarketplaceSearchResult{}, fmt.Errorf("invalid Pi marketplace response: %w", err)
	}

	pkgs := make([]domain.PiMarketplacePackage, 0, len(parsed.Objects))
	for _, obj := range parsed.Objects {
		p := obj.Package
		name := strings.TrimSpace(p.Name)
		if name == "" {
			continue
		}
		kws := make([]string, 0, len(p.Keywords))
		for _, kw := range p.Keywords {
			k := strings.TrimSpace(kw)
			if k == "" || strings.EqualFold(k, "pi-package") {
				continue
			}
			kws = append(kws, k)
			if len(kws) >= 6 {
				break
			}
		}
		updatedAt := strings.TrimSpace(p.Date)
		if updatedAt == "" {
			updatedAt = strings.TrimSpace(obj.Updated)
		}
		npmURL := strings.TrimSpace(p.Links.NPM)
		if npmURL == "" {
			npmURL = "https://www.npmjs.com/package/" + name
		}
		item := domain.PiMarketplacePackage{
			Name:             name,
			Version:          strings.TrimSpace(p.Version),
			Description:      strings.TrimSpace(p.Description),
			Source:           "npm:" + name,
			Author:           strings.TrimSpace(p.Publisher.Username),
			License:          strings.TrimSpace(p.License),
			Keywords:         kws,
			Category:         classifyPiMarketplaceCategory(name, p.Description, p.Keywords),
			MonthlyDownloads: obj.Downloads.Monthly,
			WeeklyDownloads:  obj.Downloads.Weekly,
			UpdatedAt:        updatedAt,
			NPMURL:           npmURL,
			RepositoryURL:    cleanExternalRepoURL(p.Links.Repository),
			HomepageURL:      cleanExternalRepoURL(p.Links.Homepage),
		}
		item.Compat = AssessMarketplaceMetadataCompat(item)
		pkgs = append(pkgs, item)
	}

	// Deterministic secondary ordering when browsing without a relevance-ranked search query.
	switch sortBy {
	case "popular":
		if q == "" {
			sort.SliceStable(pkgs, func(i, j int) bool {
				return pkgs[i].MonthlyDownloads > pkgs[j].MonthlyDownloads
			})
		}
	case "updated":
		sort.SliceStable(pkgs, func(i, j int) bool {
			return pkgs[i].UpdatedAt > pkgs[j].UpdatedAt
		})
	}

	nowStr := time.Now().UTC().Format(time.RFC3339)
	res := domain.PiMarketplaceSearchResult{
		Query:       q,
		Category:    cat,
		Sort:        sortBy,
		Total:       parsed.Total,
		Offset:      offset,
		HasMore:     offset+len(parsed.Objects) < parsed.Total && len(parsed.Objects) > 0,
		Packages:    pkgs,
		RefreshedAt: nowStr,
	}

	marketCacheMu.Lock()
	marketCache[cacheKey] = cachedMarketSearch{result: res, fetchedAt: time.Now()}
	marketCacheMu.Unlock()

	res.Packages = annotateInstalledMarketPackages(res.Packages, opts.Installed)
	return res, nil
}

func annotateInstalledMarketPackages(in []domain.PiMarketplacePackage, installed []domain.ManagedPlugin) []domain.PiMarketplacePackage {
	out := make([]domain.PiMarketplacePackage, len(in))
	copy(out, in)
	if len(installed) == 0 {
		return out
	}
	bySource := make(map[string]domain.ManagedPlugin, len(installed))
	byID := make(map[string]domain.ManagedPlugin, len(installed))
	byName := make(map[string]domain.ManagedPlugin, len(installed))
	for _, pl := range installed {
		if sk := normalizePiSourceKey(pl.Source); sk != "" {
			bySource[sk] = pl
		}
		byID[strings.ToLower(pl.ID)] = pl
		byName[strings.ToLower(strings.TrimSpace(pl.Name))] = pl
	}
	for i := range out {
		var matched domain.ManagedPlugin
		var ok bool
		if sk := normalizePiSourceKey(out[i].Source); sk != "" {
			matched, ok = bySource[sk]
		}
		if !ok {
			matched, ok = byName[strings.ToLower(out[i].Name)]
		}
		if !ok {
			matched, ok = byID[strings.ToLower(Slugify(out[i].Name))]
		}
		if ok {
			out[i].Installed = true
			out[i].InstalledKey = ManagedPluginKey(matched.ID)
			out[i].InstalledVersion = matched.Version
		}
	}
	return out
}

// ClearPiMarketplaceCache clears cached search/packument entries (used in tests or explicit refresh).
func ClearPiMarketplaceCache() {
	marketCacheMu.Lock()
	clear(marketCache)
	marketCacheMu.Unlock()

	packumentCacheMu.Lock()
	clear(packumentCache)
	packumentCacheMu.Unlock()
}
