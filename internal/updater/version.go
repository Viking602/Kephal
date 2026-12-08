package updater

import (
	"regexp"
	"strconv"
	"strings"
)

var semverRe = regexp.MustCompile(`(\d+)\.(\d+)(?:\.(\d+))?(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?`)

type semver struct {
	major int
	minor int
	patch int
	pre   string
	valid bool
}

// NormalizeVersion extracts a clean X.Y.Z[-prerelease] version string from a tag
// or raw version string (e.g. "v0.2.0", "release-v1.3.4-beta.1", "v1.2").
func NormalizeVersion(raw string) string {
	sv := parseSemver(raw)
	if !sv.valid {
		return ""
	}
	out := strconv.Itoa(sv.major) + "." + strconv.Itoa(sv.minor) + "." + strconv.Itoa(sv.patch)
	if sv.pre != "" {
		out += "-" + sv.pre
	}
	return out
}

func parseSemver(raw string) semver {
	s := strings.TrimSpace(raw)
	if s == "" {
		return semver{}
	}
	m := semverRe.FindStringSubmatch(s)
	if len(m) < 5 {
		return semver{}
	}
	maj, err1 := strconv.Atoi(m[1])
	min, err2 := strconv.Atoi(m[2])
	pat := 0
	var err3 error
	if m[3] != "" {
		pat, err3 = strconv.Atoi(m[3])
	}
	if err1 != nil || err2 != nil || err3 != nil {
		return semver{}
	}
	return semver{
		major: maj,
		minor: min,
		patch: pat,
		pre:   strings.TrimSpace(m[4]),
		valid: true,
	}
}

// CompareVersions compares two semantic version strings.
// Returns -1 if a < b, 0 if equal (or either is invalid), and +1 if a > b.
func CompareVersions(aRaw, bRaw string) int {
	a := parseSemver(aRaw)
	b := parseSemver(bRaw)
	if !a.valid || !b.valid {
		return 0
	}
	if a.major != b.major {
		if a.major < b.major {
			return -1
		}
		return 1
	}
	if a.minor != b.minor {
		if a.minor < b.minor {
			return -1
		}
		return 1
	}
	if a.patch != b.patch {
		if a.patch < b.patch {
			return -1
		}
		return 1
	}
	if a.pre == b.pre {
		return 0
	}
	// Stable release is newer than a prerelease of the same core version.
	if a.pre == "" {
		return 1
	}
	if b.pre == "" {
		return -1
	}
	return comparePrerelease(a.pre, b.pre)
}

// IsNewerVersion reports whether latest is strictly newer than current.
func IsNewerVersion(current, latest string) bool {
	return CompareVersions(current, latest) < 0
}

func comparePrerelease(a, b string) int {
	pa := strings.Split(a, ".")
	pb := strings.Split(b, ".")
	for i := 0; i < len(pa) && i < len(pb); i++ {
		if pa[i] == pb[i] {
			continue
		}
		na, erra := strconv.Atoi(pa[i])
		nb, errb := strconv.Atoi(pb[i])
		switch {
		case erra == nil && errb == nil:
			if na < nb {
				return -1
			}
			return 1
		case erra == nil:
			// SemVer 2.0.0 §11.4.3: numeric identifiers always have lower precedence than non-numeric.
			return -1
		case errb == nil:
			return 1
		default:
			if pa[i] < pb[i] {
				return -1
			}
			return 1
		}
	}
	if len(pa) < len(pb) {
		return -1
	}
	if len(pa) > len(pb) {
		return 1
	}
	return 0
}
