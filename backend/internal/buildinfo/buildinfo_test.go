package buildinfo

import (
	"path/filepath"
	"testing"
)

func TestChannelAndDefaults(t *testing.T) {
	if compiledChannel == ChannelDev {
		if !IsDev() || AppTitle() != "Kephal Dev" || DefaultDataDirName() != ".kephal-dev" || BinaryBaseName() != "kephal-dev" {
			t.Fatalf("unexpected dev buildinfo: channel=%q title=%q dir=%q bin=%q",
				Channel(), AppTitle(), DefaultDataDirName(), BinaryBaseName())
		}
		return
	}

	t.Setenv("KEPHAL_DEV", "")
	t.Setenv("KEPHAL_CHANNEL", "")
	if IsDev() || Channel() != ChannelRelease || AppTitle() != "Kephal" || DefaultDataDirName() != ".kephal" || BinaryBaseName() != "kephal" {
		t.Fatalf("unexpected release defaults: channel=%q title=%q dir=%q bin=%q",
			Channel(), AppTitle(), DefaultDataDirName(), BinaryBaseName())
	}

	t.Setenv("KEPHAL_DEV", "1")
	if !IsDev() || Channel() != ChannelDev || AppTitle() != "Kephal Dev" || DefaultDataDirName() != ".kephal-dev" || BinaryBaseName() != "kephal-dev" {
		t.Fatalf("expected KEPHAL_DEV=1 to switch to dev edition: channel=%q title=%q dir=%q bin=%q",
			Channel(), AppTitle(), DefaultDataDirName(), BinaryBaseName())
	}

	t.Setenv("KEPHAL_DEV", "")
	t.Setenv("KEPHAL_CHANNEL", "dev")
	if !IsDev() || Channel() != ChannelDev {
		t.Fatalf("expected KEPHAL_CHANNEL=dev to switch to dev edition: channel=%q", Channel())
	}

	dir, err := DefaultDataDir()
	if err != nil {
		t.Fatalf("DefaultDataDir: %v", err)
	}
	if filepath.Base(dir) != ".kephal-dev" {
		t.Fatalf("expected .kephal-dev data dir, got %q", dir)
	}
	rel, err := SharedReleaseDataDir()
	if err != nil {
		t.Fatalf("SharedReleaseDataDir: %v", err)
	}
	if filepath.Base(rel) != ".kephal" {
		t.Fatalf("expected .kephal shared release dir, got %q", rel)
	}
}

func TestFingerprintComparison(t *testing.T) {
	older := "release:1000:1700000000000000000"
	newer := "release:1200:1700000060000000000"
	sameTimeDiffSize := "release:1300:1700000060000000000"

	if ch, sz, ns, ok := ParseFingerprint(older); !ok || ch != "release" || sz != 1000 || ns != 1700000000000000000 {
		t.Fatalf("ParseFingerprint failed: ch=%q sz=%d ns=%d ok=%v", ch, sz, ns, ok)
	}
	if _, _, _, ok := ParseFingerprint("release:unknown"); ok {
		t.Fatal("expected release:unknown to fail ParseFingerprint")
	}

	if !IsOlderFingerprint("", newer) {
		t.Fatal("legacy daemon with empty BuildID must be detected as older")
	}
	if !IsOlderFingerprint(older, newer) {
		t.Fatal("older timestamp must be detected as older")
	}
	if IsOlderFingerprint(newer, newer) {
		t.Fatal("identical fingerprint must not be detected as older")
	}
	if IsOlderFingerprint(newer, older) {
		t.Fatal("newer running daemon must not be detected as older than an older GUI")
	}
	if !IsOlderFingerprint(sameTimeDiffSize, newer) {
		t.Fatal("same timestamp with different binary size must be detected as stale")
	}
	if IsOlderFingerprint(older, "release:unknown") || IsOlderFingerprint(older, "") {
		t.Fatal("unknown local fingerprint must not flag running daemon as older")
	}
	if FormatBuildTime(newer) == "" {
		t.Fatal("expected non-empty formatted build time")
	}
	if FormatBuildTime("") != "" {
		t.Fatal("expected empty formatted build time for empty fingerprint")
	}
}

func TestVersionAndGitHubRepo(t *testing.T) {
	if Version() == "" {
		t.Fatal("expected non-empty default version")
	}
	t.Setenv("KEPHAL_UPDATE_REPO", "")
	if got := GitHubRepo(); got != DefaultGitHubRepo {
		t.Fatalf("expected default GitHubRepo %q, got %q", DefaultGitHubRepo, got)
	}
	if got := ReleasesURL(); got != "https://github.com/Viking602/Kephal/releases" {
		t.Fatalf("unexpected ReleasesURL %q", got)
	}

	t.Setenv("KEPHAL_UPDATE_REPO", "https://github.com/acme/kephal-fork.git")
	if got := GitHubRepo(); got != "acme/kephal-fork" {
		t.Fatalf("expected normalized override repo, got %q", got)
	}

	t.Setenv("KEPHAL_UPDATE_REPO", "not-a-valid-repo")
	if got := GitHubRepo(); got != DefaultGitHubRepo {
		t.Fatalf("expected invalid repo override to fall back to default, got %q", got)
	}
}
