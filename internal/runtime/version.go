package runtime

import (
	"context"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	goruntime "runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"
)

var semverPattern = regexp.MustCompile(`(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)`)

// ExtractSemver pulls the first X.Y.Z[-prerelease] token from a CLI version string
// such as "codex-cli 0.167.2", "2.1.292 (Claude Code)", "rust-v0.171.0", or "1.5.13".
func ExtractSemver(raw string) string {
	m := semverPattern.FindStringSubmatch(strings.TrimSpace(raw))
	if len(m) < 2 {
		return ""
	}
	return m[1]
}

type parsedSemver struct {
	major, minor, patch int
	pre                 string
	valid               bool
}

func parseSemver(raw string) parsedSemver {
	sv := ExtractSemver(raw)
	if sv == "" {
		return parsedSemver{}
	}
	core, pre, _ := strings.Cut(sv, "-")
	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return parsedSemver{}
	}
	maj, err1 := strconv.Atoi(parts[0])
	min, err2 := strconv.Atoi(parts[1])
	pat, err3 := strconv.Atoi(parts[2])
	if err1 != nil || err2 != nil || err3 != nil {
		return parsedSemver{}
	}
	return parsedSemver{major: maj, minor: min, patch: pat, pre: pre, valid: true}
}

// IsNewerVersion reports whether latest is strictly newer than installed.
func IsNewerVersion(installed, latest string) bool {
	a := parseSemver(installed)
	b := parseSemver(latest)
	if !a.valid || !b.valid {
		return false
	}
	if a.major != b.major {
		return b.major > a.major
	}
	if a.minor != b.minor {
		return b.minor > a.minor
	}
	if a.patch != b.patch {
		return b.patch > a.patch
	}
	// Stable release is newer than pre-release of the same core version.
	if a.pre != "" && b.pre == "" {
		return true
	}
	if a.pre == "" && b.pre != "" {
		return false
	}
	return comparePreRelease(a.pre, b.pre) < 0
}

func comparePreRelease(a, b string) int {
	if a == b {
		return 0
	}
	pa := strings.Split(a, ".")
	pb := strings.Split(b, ".")
	for i := 0; i < len(pa) && i < len(pb); i++ {
		if pa[i] == pb[i] {
			continue
		}
		na, erra := strconv.Atoi(pa[i])
		nb, errb := strconv.Atoi(pb[i])
		if erra == nil && errb == nil {
			if na < nb {
				return -1
			}
			return 1
		}
		if pa[i] < pb[i] {
			return -1
		}
		return 1
	}
	if len(pa) < len(pb) {
		return -1
	}
	return 1
}

// FormatCredits formats a numeric credit balance string cleanly with thousands separators.
func FormatCredits(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	f, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
		return s
	}
	neg := f < 0
	if neg {
		f = -f
	}
	var formatted string
	switch {
	case f >= 100:
		formatted = addThousandsCommas(strconv.FormatInt(int64(math.Round(f)), 10))
	case math.Abs(f-math.Round(f)) < 0.005:
		formatted = strconv.FormatInt(int64(math.Round(f)), 10)
	default:
		formatted = strings.TrimRight(strings.TrimRight(fmt.Sprintf("%.2f", f), "0"), ".")
	}
	if neg {
		return "-" + formatted
	}
	return formatted
}

func addThousandsCommas(digits string) string {
	n := len(digits)
	if n <= 3 {
		return digits
	}
	var b strings.Builder
	rem := n % 3
	if rem > 0 {
		b.WriteString(digits[:rem])
	}
	for i := rem; i < n; i += 3 {
		if b.Len() > 0 {
			b.WriteByte(',')
		}
		b.WriteString(digits[i : i+3])
	}
	return b.String()
}

type versionCacheEntry struct {
	version   string
	fetchedAt time.Time
}

const versionCacheTTL = 15 * time.Minute

var (
	versionCacheMu sync.Mutex
	versionCache   = map[string]versionCacheEntry{}
	versionClient  = &http.Client{Timeout: 3500 * time.Millisecond}
)

// InvalidateVersionCache clears cached upstream latest-version checks so the next
// live probe fetches fresh release metadata.
func InvalidateVersionCache(runtimeID string) {
	versionCacheMu.Lock()
	defer versionCacheMu.Unlock()
	id := strings.ToLower(strings.TrimSpace(runtimeID))
	if id == "" {
		clear(versionCache)
		return
	}
	delete(versionCache, id)
}

// CheckLatestVersion fetches (with a 15-minute in-memory cache) the latest official
// CLI version for runtimeID and reports whether it is strictly newer than installed.
func CheckLatestVersion(ctx context.Context, runtimeID, installed string) (string, bool) {
	id := strings.ToLower(strings.TrimSpace(runtimeID))
	if id == "" {
		return "", false
	}
	versionCacheMu.Lock()
	if entry, ok := versionCache[id]; ok && time.Since(entry.fetchedAt) < versionCacheTTL {
		versionCacheMu.Unlock()
		return entry.version, IsNewerVersion(installed, entry.version)
	}
	versionCacheMu.Unlock()

	latest := fetchLatestVersion(ctx, id)
	if latest != "" {
		versionCacheMu.Lock()
		versionCache[id] = versionCacheEntry{version: latest, fetchedAt: time.Now()}
		versionCacheMu.Unlock()
	}
	return latest, IsNewerVersion(installed, latest)
}

func fetchLatestVersion(parent context.Context, runtimeID string) string {
	ctx, cancel := context.WithTimeout(parent, 3500*time.Millisecond)
	defer cancel()

	switch runtimeID {
	case "codex":
		if v := fetchJSONTagVersion(ctx, "https://releases.openai.com/codex/channels/latest"); v != "" {
			return v
		}
		if v := fetchJSONTagVersion(ctx, "https://api.github.com/repos/openai/codex/releases/latest"); v != "" {
			return v
		}
		return readLocalCodexLatestVersion()
	case "claude":
		if body, ok := fetchShortText(ctx, "https://downloads.claude.ai/claude-code-releases/latest"); ok {
			return ExtractSemver(body)
		}
		return ""
	case "agy":
		plat := agyManifestPlatform(goruntime.GOOS, goruntime.GOARCH)
		if plat == "" {
			return ""
		}
		url := "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/" + plat + ".json"
		if body, ok := fetchShortText(ctx, url); ok {
			var m struct {
				Version string `json:"version"`
			}
			if json.Unmarshal([]byte(body), &m) == nil {
				return ExtractSemver(m.Version)
			}
		}
		return ""
	case "pi":
		if v := fetchJSONTagVersion(ctx, "https://registry.npmjs.org/@earendil-works/pi-coding-agent/latest"); v != "" {
			return v
		}
		return fetchJSONTagVersion(ctx, "https://api.github.com/repos/earendil-works/pi/releases/latest")
	case "dim":
		if v := fetchJSONTagVersion(ctx, "https://registry.npmjs.org/dimcode/alpha"); v != "" {
			return v
		}
		if v := fetchJSONTagVersion(ctx, "https://registry.npmjs.org/dimcode-alpha/alpha"); v != "" {
			return v
		}
		return fetchGitHubReleaseArrayVersion(ctx, "https://api.github.com/repos/arcships/dim/releases?per_page=5")
	default:
		return ""
	}
}

func fetchGitHubReleaseArrayVersion(ctx context.Context, url string) string {
	body, ok := fetchShortText(ctx, url)
	if !ok {
		return ""
	}
	var releases []struct {
		TagName string `json:"tag_name"`
		Draft   bool   `json:"draft"`
	}
	if json.Unmarshal([]byte(body), &releases) != nil {
		return ""
	}
	for _, rel := range releases {
		if rel.Draft {
			continue
		}
		if v := ExtractSemver(rel.TagName); v != "" {
			return v
		}
	}
	return ""
}

func agyManifestPlatform(goos, goarch string) string {
	switch goos {
	case "windows", "darwin", "linux":
	default:
		return ""
	}
	switch goarch {
	case "amd64", "arm64":
		return goos + "_" + goarch
	default:
		return ""
	}
}

func fetchShortText(ctx context.Context, url string) (string, bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return "", false
	}
	req.Header.Set("User-Agent", "vortex")
	resp, err := versionClient.Do(req)
	if err != nil {
		return "", false
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", false
	}
	// Release metadata JSON for Codex can include an assets list (~150KB).
	b, err := io.ReadAll(io.LimitReader(resp.Body, 512<<10))
	if err != nil {
		return "", false
	}
	return strings.TrimSpace(string(b)), true
}

func fetchJSONTagVersion(ctx context.Context, url string) string {
	body, ok := fetchShortText(ctx, url)
	if !ok {
		return ""
	}
	var rel struct {
		TagName string `json:"tag_name"`
		Version string `json:"version"`
	}
	if json.Unmarshal([]byte(body), &rel) != nil {
		return ""
	}
	if v := ExtractSemver(rel.TagName); v != "" {
		return v
	}
	return ExtractSemver(rel.Version)
}

func readLocalCodexLatestVersion() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	b, err := os.ReadFile(filepath.Join(home, ".codex", "version.json"))
	if err != nil {
		return ""
	}
	var cached struct {
		LatestVersion string `json:"latest_version"`
	}
	if json.Unmarshal(b, &cached) != nil {
		return ""
	}
	return ExtractSemver(cached.LatestVersion)
}
