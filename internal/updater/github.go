package updater

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"kephal/internal/domain"
)

const (
	defaultGitHubAPIBase = "https://api.github.com"
	maxReleasesBodyBytes = 4 << 20 // 4 MiB
	maxChecksumBodyBytes = 1 << 20 // 1 MiB
)

type githubRelease struct {
	TagName     string        `json:"tag_name"`
	Name        string        `json:"name"`
	Body        string        `json:"body"`
	HTMLURL     string        `json:"html_url"`
	Draft       bool          `json:"draft"`
	Prerelease  bool          `json:"prerelease"`
	PublishedAt string        `json:"published_at"`
	Assets      []githubAsset `json:"assets"`
}

func resolveGitHubAPIBase(override string) string {
	if s := strings.TrimRight(strings.TrimSpace(override), "/"); s != "" {
		return s
	}
	if env := strings.TrimRight(strings.TrimSpace(os.Getenv("KEPHAL_UPDATE_API_BASE")), "/"); env != "" {
		return env
	}
	return defaultGitHubAPIBase
}

func githubAuthToken() string {
	for _, key := range []string{"KEPHAL_GITHUB_TOKEN", "GITHUB_TOKEN", "GH_TOKEN"} {
		if tok := strings.TrimSpace(os.Getenv(key)); tok != "" {
			return tok
		}
	}
	return ""
}

func (m *Manager) newGitHubRequest(ctx context.Context, rawURL string, accept string) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", fmt.Sprintf("Kephal/%s (%s/%s)", m.currentVersion, m.goos, m.goarch))
	if accept != "" {
		req.Header.Set("Accept", accept)
	}
	if strings.HasPrefix(strings.ToLower(rawURL), strings.ToLower(m.apiBase)) {
		req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
		if tok := githubAuthToken(); tok != "" {
			req.Header.Set("Authorization", "Bearer "+tok)
		}
	}
	return req, nil
}

type fetchReleasesResult struct {
	releases    []githubRelease
	notModified bool
	etag        string
}

func (m *Manager) fetchGitHubReleases(ctx context.Context, etag string) (fetchReleasesResult, error) {
	endpoint := fmt.Sprintf("%s/repos/%s/releases?per_page=20", m.apiBase, m.repo)
	req, err := m.newGitHubRequest(ctx, endpoint, "application/vnd.github+json")
	if err != nil {
		return fetchReleasesResult{}, err
	}
	if strings.TrimSpace(etag) != "" {
		req.Header.Set("If-None-Match", etag)
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return fetchReleasesResult{}, fmt.Errorf("failed to reach GitHub Releases: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotModified {
		return fetchReleasesResult{notModified: true, etag: etag}, nil
	}
	if resp.StatusCode == http.StatusNotFound {
		return fetchReleasesResult{}, fmt.Errorf("GitHub repository %s was not found (HTTP 404)", m.repo)
	}
	if resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusTooManyRequests {
		if resetRaw := strings.TrimSpace(resp.Header.Get("X-RateLimit-Reset")); resetRaw != "" {
			if ts, perr := strconv.ParseInt(resetRaw, 10, 64); perr == nil && ts > 0 {
				resetAt := time.Unix(ts, 0).Local().Format("15:04")
				return fetchReleasesResult{}, fmt.Errorf("GitHub API rate limit exceeded (resets at %s)", resetAt)
			}
		}
		return fetchReleasesResult{}, fmt.Errorf("GitHub API rate limit exceeded (HTTP %d)", resp.StatusCode)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fetchReleasesResult{}, fmt.Errorf("GitHub Releases returned HTTP %d", resp.StatusCode)
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxReleasesBodyBytes))
	if err != nil {
		return fetchReleasesResult{}, fmt.Errorf("read GitHub Releases response: %w", err)
	}
	var releases []githubRelease
	if err := json.Unmarshal(raw, &releases); err != nil {
		return fetchReleasesResult{}, fmt.Errorf("parse GitHub Releases JSON: %w", err)
	}
	return fetchReleasesResult{
		releases: releases,
		etag:     strings.TrimSpace(resp.Header.Get("ETag")),
	}, nil
}

// selectBestRelease picks the highest semantic version among non-draft GitHub releases,
// respecting the includePrerelease flag.
func selectBestRelease(releases []githubRelease, includePrerelease bool) (githubRelease, string, bool) {
	var best githubRelease
	var bestVer string
	found := false
	for _, rel := range releases {
		if rel.Draft {
			continue
		}
		if rel.Prerelease && !includePrerelease {
			continue
		}
		ver := NormalizeVersion(rel.TagName)
		if ver == "" {
			ver = NormalizeVersion(rel.Name)
		}
		if ver == "" {
			continue
		}
		if !found || CompareVersions(bestVer, ver) < 0 {
			best = rel
			bestVer = ver
			found = true
		}
	}
	return best, bestVer, found
}

func (m *Manager) buildReleaseInfo(ctx context.Context, rel githubRelease, ver string) *domain.AppUpdateRelease {
	asset, checksumURL := SelectAsset(rel.Assets, m.goos, m.goarch, m.isDev)
	if asset != nil && asset.SHA256 == "" && checksumURL != "" {
		if sha := m.fetchChecksumSHA256(ctx, checksumURL, asset.Name); sha != "" {
			asset.SHA256 = sha
		}
	}
	name := strings.TrimSpace(rel.Name)
	if name == "" {
		name = strings.TrimSpace(rel.TagName)
	}
	htmlURL := strings.TrimSpace(rel.HTMLURL)
	if htmlURL == "" {
		htmlURL = m.releasesURL
	}
	return &domain.AppUpdateRelease{
		TagName:     strings.TrimSpace(rel.TagName),
		Version:     ver,
		Name:        name,
		Body:        strings.TrimSpace(rel.Body),
		HTMLURL:     htmlURL,
		PublishedAt: strings.TrimSpace(rel.PublishedAt),
		Prerelease:  rel.Prerelease,
		Asset:       asset,
	}
}

func (m *Manager) fetchChecksumSHA256(ctx context.Context, checksumURL, assetName string) string {
	cctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	req, err := m.newGitHubRequest(cctx, checksumURL, "text/plain, application/octet-stream")
	if err != nil {
		return ""
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return ""
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxChecksumBodyBytes))
	if err != nil {
		return ""
	}
	return ParseChecksumText(string(raw), assetName)
}
