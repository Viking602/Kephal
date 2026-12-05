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
	t.Setenv("VORTEX_DEV", "")
	t.Setenv("VORTEX_CHANNEL", "")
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

	t.Setenv("KEPHAL_CHANNEL", "")
	t.Setenv("VORTEX_DEV", "1")
	if !IsDev() {
		t.Fatal("expected legacy VORTEX_DEV=1 to keep the dev profile")
	}
	t.Setenv("KEPHAL_CHANNEL", "release")
	if IsDev() {
		t.Fatal("expected KEPHAL_CHANNEL to override the legacy edition")
	}
}
