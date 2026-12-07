package browser

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestResolveBundledEngineBesideExecutable(t *testing.T) {
	if runtime.GOOS == "darwin" {
		t.Skip("Windows/Linux bundled side-by-side CEF layout test")
	}
	installDir := t.TempDir()
	fakeExe := filepath.Join(installDir, "kephal.exe")
	if runtime.GOOS == "linux" {
		fakeExe = filepath.Join(installDir, "kephal")
	}
	if err := os.WriteFile(fakeExe, []byte("exe"), 0o755); err != nil {
		t.Fatal(err)
	}

	bundleDir := filepath.Join(installDir, EngineBundleName)
	if err := os.MkdirAll(bundleDir, 0o755); err != nil {
		t.Fatal(err)
	}
	libName := "libcef.so"
	if runtime.GOOS == "windows" {
		libName = "libcef.dll"
	}
	if err := os.WriteFile(filepath.Join(bundleDir, libName), []byte("cef"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bundleDir, "engine.json"), []byte(`{"version":"158.0.8127.89.1","cef_rel":"."}`), 0o644); err != nil {
		t.Fatal(err)
	}

	eng := resolveBundledEngineFromExe(fakeExe, true)
	if eng == nil {
		t.Fatal("expected bundled CEF engine resolved beside executable")
	}
	if !eng.Bundled {
		t.Fatalf("expected Bundled=true, got %+v", eng)
	}
	if eng.Version != "158.0.8127.89.1" {
		t.Fatalf("expected version read from engine.json, got %q", eng.Version)
	}
	if eng.BinaryPath != fakeExe || len(eng.ExtraArgs) != 1 || eng.ExtraArgs[0] != "browser-engine" {
		t.Fatalf("expected merged desktop executable browser-engine subcommand, got bin=%q args=%v", eng.BinaryPath, eng.ExtraArgs)
	}
	if eng.CEFDir != bundleDir {
		t.Fatalf("expected CEFDir=%q, got %q", bundleDir, eng.CEFDir)
	}
	foundCEFEnv := false
	for _, kv := range eng.ExtraEnv {
		if kv == "CEF_PATH="+bundleDir {
			foundCEFEnv = true
		}
	}
	if !foundCEFEnv {
		t.Fatalf("expected CEF_PATH=%s in ExtraEnv, got %v", bundleDir, eng.ExtraEnv)
	}
}

func TestResolveBundledEngineFlatBrowserEngineDir(t *testing.T) {
	if runtime.GOOS == "darwin" {
		t.Skip("Windows/Linux bundled side-by-side CEF layout test")
	}
	installDir := t.TempDir()
	fakeExe := filepath.Join(installDir, "kephal.exe")
	if err := os.WriteFile(fakeExe, []byte("exe"), 0o755); err != nil {
		t.Fatal(err)
	}
	flatDir := filepath.Join(installDir, "browser-engine")
	if err := os.MkdirAll(flatDir, 0o755); err != nil {
		t.Fatal(err)
	}
	libName := "libcef.so"
	if runtime.GOOS == "windows" {
		libName = "libcef.dll"
	}
	if err := os.WriteFile(filepath.Join(flatDir, libName), []byte("cef"), 0o644); err != nil {
		t.Fatal(err)
	}

	eng := resolveBundledEngineFromExe(fakeExe, true)
	if eng == nil || !eng.Bundled || !strings.EqualFold(eng.CEFDir, flatDir) {
		t.Fatalf("expected bundled engine resolved from sibling browser-engine dir, got %+v", eng)
	}
}

func TestBundledVersionReadsMacOSResourcesMetadata(t *testing.T) {
	bundleDir := t.TempDir()
	resDir := filepath.Join(bundleDir, "Contents", "Resources")
	if err := os.MkdirAll(resDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(resDir, "engine.json"), []byte(`{"version":"158.0.8127.89.7"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := bundledVersionOrDefault(bundleDir); got != "158.0.8127.89.7" {
		t.Fatalf("expected Contents/Resources/engine.json version, got %q", got)
	}
}
