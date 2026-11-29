package buildinfo

import (
	"path/filepath"
	"testing"
)

func TestChannelAndDefaults(t *testing.T) {
	if compiledChannel == ChannelDev {
		if !IsDev() || AppTitle() != "Vortex Dev" || DefaultDataDirName() != ".vortex-dev" || BinaryBaseName() != "vortex-dev" {
			t.Fatalf("unexpected dev buildinfo: channel=%q title=%q dir=%q bin=%q",
				Channel(), AppTitle(), DefaultDataDirName(), BinaryBaseName())
		}
		return
	}

	t.Setenv("VORTEX_DEV", "")
	t.Setenv("VORTEX_CHANNEL", "")
	if IsDev() || Channel() != ChannelRelease || AppTitle() != "Vortex" || DefaultDataDirName() != ".vortex" || BinaryBaseName() != "vortex" {
		t.Fatalf("unexpected release defaults: channel=%q title=%q dir=%q bin=%q",
			Channel(), AppTitle(), DefaultDataDirName(), BinaryBaseName())
	}

	t.Setenv("VORTEX_DEV", "1")
	if !IsDev() || Channel() != ChannelDev || AppTitle() != "Vortex Dev" || DefaultDataDirName() != ".vortex-dev" || BinaryBaseName() != "vortex-dev" {
		t.Fatalf("expected VORTEX_DEV=1 to switch to dev edition: channel=%q title=%q dir=%q bin=%q",
			Channel(), AppTitle(), DefaultDataDirName(), BinaryBaseName())
	}

	t.Setenv("VORTEX_DEV", "")
	t.Setenv("VORTEX_CHANNEL", "dev")
	if !IsDev() || Channel() != ChannelDev {
		t.Fatalf("expected VORTEX_CHANNEL=dev to switch to dev edition: channel=%q", Channel())
	}

	dir, err := DefaultDataDir()
	if err != nil {
		t.Fatalf("DefaultDataDir: %v", err)
	}
	if filepath.Base(dir) != ".vortex-dev" {
		t.Fatalf("expected .vortex-dev data dir, got %q", dir)
	}
	rel, err := SharedReleaseDataDir()
	if err != nil {
		t.Fatalf("SharedReleaseDataDir: %v", err)
	}
	if filepath.Base(rel) != ".vortex" {
		t.Fatalf("expected .vortex shared release dir, got %q", rel)
	}
}
