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
