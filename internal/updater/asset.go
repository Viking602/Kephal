package updater

import (
	"path/filepath"
	"regexp"
	"strings"

	"kephal/internal/domain"
)

type githubAsset struct {
	Name               string `json:"name"`
	BrowserDownloadURL string `json:"browser_download_url"`
	Size               int64  `json:"size"`
	ContentType        string `json:"content_type"`
	Digest             string `json:"digest,omitempty"`
}

var hex64Re = regexp.MustCompile(`(?i)\b([0-9a-f]{64})\b`)

// SelectAsset picks the best downloadable release asset for the given OS, arch, and channel.
// It also resolves any SHA-256 digest declared natively on the asset (GitHub's digest field)
// or returns a companion checksum asset URL when a SHA256SUMS / *.sha256 file is present.
func SelectAsset(assets []githubAsset, goos, goarch string, isDev bool) (selected *domain.AppUpdateAsset, checksumURL string) {
	goos = strings.ToLower(strings.TrimSpace(goos))
	goarch = strings.ToLower(strings.TrimSpace(goarch))

	bestScore := -1
	var bestAsset githubAsset
	for _, a := range assets {
		if strings.TrimSpace(a.Name) == "" || strings.TrimSpace(a.BrowserDownloadURL) == "" {
			continue
		}
		if isMetadataOrChecksumAsset(a.Name) {
			continue
		}
		score := scoreAsset(a.Name, goos, goarch, isDev)
		if score > bestScore {
			bestScore = score
			bestAsset = a
		}
	}
	if bestScore < 0 {
		return nil, ""
	}

	out := &domain.AppUpdateAsset{
		Name:        bestAsset.Name,
		DownloadURL: bestAsset.BrowserDownloadURL,
		Size:        bestAsset.Size,
		ContentType: bestAsset.ContentType,
		SHA256:      parseAssetDigestSHA256(bestAsset.Digest),
	}
	if out.SHA256 == "" {
		checksumURL = findChecksumAssetURL(assets, bestAsset.Name)
	}
	return out, checksumURL
}

func isMetadataOrChecksumAsset(name string) bool {
	low := strings.ToLower(strings.TrimSpace(name))
	if low == "" {
		return true
	}
	for _, ext := range []string{".sha256", ".sha256sum", ".sha512", ".sig", ".asc", ".minisig", ".txt", ".json", ".yml", ".yaml", ".md", ".blockmap"} {
		if strings.HasSuffix(low, ext) {
			return true
		}
	}
	return strings.Contains(low, "checksums") || strings.Contains(low, "sha256sums")
}

func isDevAssetName(low string) bool {
	return strings.Contains(low, "kephal-dev") || strings.Contains(low, "kephal_dev") || strings.Contains(low, "kephal dev")
}

func scoreAsset(name, goos, goarch string, isDev bool) int {
	low := strings.ToLower(strings.TrimSpace(name))
	devNamed := isDevAssetName(low)
	if !isDev && devNamed {
		return -1
	}

	osMatched, formatScore := matchOSAndFormat(low, goos)
	if !osMatched {
		return -1
	}
	archScore := matchArch(low, goos, goarch)
	if archScore < 0 {
		return -1
	}

	score := formatScore + archScore
	if isDev {
		if devNamed {
			score += 200
		}
	} else {
		score += 100
	}
	if strings.Contains(low, "kephal") {
		score += 10
	}
	return score
}

func matchOSAndFormat(low, goos string) (bool, int) {
	hasDarwin := containsAny(low, "darwin", "macos", "osx", "-mac-", "_mac_", ".dmg")
	hasWindows := containsAny(low, "windows", "win64", "win32", "-win-", "_win_", ".exe", ".msi")
	hasLinux := containsAny(low, "linux", ".appimage", ".deb", ".rpm", ".pkg.tar.zst", ".pkg.tar.xz")

	switch goos {
	case "darwin":
		if hasWindows || hasLinux {
			return false, 0
		}
		if !hasDarwin {
			return false, 0
		}
		switch {
		case strings.HasSuffix(low, ".dmg"):
			return true, 90
		case strings.HasSuffix(low, ".zip"):
			return true, 75
		case strings.HasSuffix(low, ".tar.gz") || strings.HasSuffix(low, ".tgz"):
			return true, 70
		case strings.HasSuffix(low, ".pkg"):
			return true, 60
		default:
			return false, 0
		}
	case "windows":
		if hasDarwin || hasLinux {
			return false, 0
		}
		if !hasWindows {
			return false, 0
		}
		switch {
		case strings.HasSuffix(low, ".exe") && strings.Contains(low, "setup"):
			return true, 95
		case strings.HasSuffix(low, ".exe"):
			return true, 85
		case strings.HasSuffix(low, ".msi"):
			return true, 75
		case strings.HasSuffix(low, ".zip"):
			return true, 65
		default:
			return false, 0
		}
	case "linux":
		if hasDarwin || hasWindows {
			return false, 0
		}
		if !hasLinux {
			return false, 0
		}
		switch {
		case strings.HasSuffix(low, ".tar.gz") || strings.HasSuffix(low, ".tgz"):
			return true, 85
		case strings.HasSuffix(low, ".appimage"):
			return true, 80
		case strings.HasSuffix(low, ".pkg.tar.zst") || strings.HasSuffix(low, ".pkg.tar.xz"):
			return true, 75
		case strings.HasSuffix(low, ".deb"):
			return true, 70
		case strings.HasSuffix(low, ".rpm"):
			return true, 65
		case strings.HasSuffix(low, ".zip"):
			return true, 60
		default:
			return false, 0
		}
	default:
		return false, 0
	}
}

func matchArch(low, goos, goarch string) int {
	hasArm64 := containsAny(low, "arm64", "aarch64", "apple-silicon", "apple_silicon")
	hasAmd64 := containsAny(low, "amd64", "x86_64", "x64", "win64", "intel")
	hasUniversal := containsAny(low, "universal", "all-arch")

	switch goarch {
	case "arm64":
		if hasArm64 {
			return 50
		}
		if goos == "darwin" && hasUniversal {
			return 35
		}
		if hasAmd64 {
			return -1
		}
		// Unspecified arch (e.g. a single universal DMG) only accepted as fallback.
		return 10
	case "amd64":
		if hasAmd64 {
			return 50
		}
		if goos == "darwin" && hasUniversal {
			return 35
		}
		if hasArm64 {
			return -1
		}
		return 10
	default:
		if strings.Contains(low, goarch) {
			return 50
		}
		if !hasArm64 && !hasAmd64 {
			return 10
		}
		return -1
	}
}

func containsAny(s string, needles ...string) bool {
	for _, n := range needles {
		if strings.Contains(s, n) {
			return true
		}
	}
	return false
}

func parseAssetDigestSHA256(digest string) string {
	d := strings.TrimSpace(digest)
	if !strings.HasPrefix(strings.ToLower(d), "sha256:") {
		return ""
	}
	hexPart := strings.TrimSpace(d[len("sha256:"):])
	if len(hexPart) == 64 && hex64Re.MatchString(hexPart) {
		return strings.ToLower(hexPart)
	}
	return ""
}

func findChecksumAssetURL(assets []githubAsset, targetName string) string {
	lowTarget := strings.ToLower(strings.TrimSpace(targetName))
	var genericURL string
	for _, a := range assets {
		if strings.TrimSpace(a.BrowserDownloadURL) == "" {
			continue
		}
		low := strings.ToLower(strings.TrimSpace(a.Name))
		if low == lowTarget+".sha256" || low == lowTarget+".sha256sum" {
			return a.BrowserDownloadURL
		}
		if genericURL == "" && (low == "sha256sums" || low == "sha256sums.txt" || low == "checksums.txt" || strings.Contains(low, "sha256sums") || strings.Contains(low, "checksums")) {
			genericURL = a.BrowserDownloadURL
		}
	}
	return genericURL
}

// ParseChecksumText extracts the SHA-256 hex digest for targetAssetName from a
// SHA256SUMS / checksums.txt or single-file *.sha256 payload.
func ParseChecksumText(body, targetAssetName string) string {
	targetBase := strings.ToLower(filepath.Base(strings.TrimSpace(targetAssetName)))
	lines := strings.Split(body, "\n")
	var singleHash string
	nonEmpty := 0
	for _, rawLine := range lines {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		nonEmpty++
		m := hex64Re.FindStringSubmatch(line)
		if len(m) < 2 {
			continue
		}
		hash := strings.ToLower(m[1])
		fields := strings.Fields(line)
		if len(fields) == 1 {
			singleHash = hash
			continue
		}
		// Supports both "<hash>  <filename>" (shasum/sha256sum) and "SHA256 (<filename>) = <hash>" (BSD).
		for _, f := range fields {
			cand := strings.TrimLeft(f, "*")
			cand = strings.Trim(cand, "()")
			if strings.EqualFold(filepath.Base(cand), targetBase) {
				return hash
			}
		}
	}
	if nonEmpty == 1 && singleHash != "" {
		return singleHash
	}
	return ""
}
