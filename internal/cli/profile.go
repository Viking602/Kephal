package cli

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"kephal/internal/buildinfo"
	"kephal/internal/store"
)

func dataDirEnv() string {
	if dir := os.Getenv("KEPHAL_DATA_DIR"); dir != "" {
		return dir
	}
	return os.Getenv("VORTEX_DATA_DIR")
}

func resolveDataDir(dataDir string) (string, error) {
	if dataDir != "" {
		return filepath.Abs(dataDir)
	}
	current, err := buildinfo.DefaultDataDir()
	if err != nil {
		return "", err
	}
	current, err = filepath.Abs(current)
	if err != nil {
		return "", err
	}
	if exists, err := store.HasDatabase(current); err != nil || exists {
		return current, err
	}
	legacy, err := previousDefaultDatabase(current)
	if err != nil {
		return "", err
	}
	if legacy != "" {
		// Keep worktrees, native profiles and preferences at their original paths.
		return filepath.Dir(legacy), nil
	}
	return current, nil
}

func previousDefaultDatabase(current string) (string, error) {
	oldName := strings.Replace(filepath.Base(current), ".kephal", ".vortex", 1)
	legacy, err := store.LegacyDatabasePath(filepath.Join(filepath.Dir(current), oldName))
	if err != nil || legacy != "" || buildinfo.IsDev() {
		return legacy, err
	}
	if config, err := os.UserConfigDir(); err == nil {
		return store.LegacyDatabasePath(filepath.Join(config, "akivli"))
	}
	return "", nil
}

// restoreLegacyProfileFiles runs before the GUI or daemon reads its settings.
// An explicit directory only uses its own files. The previous default profile
// is considered when a new default profile has already been initialized.
func restoreLegacyProfileFiles(dir string) (string, error) {
	current, err := buildinfo.DefaultDataDir()
	if err != nil || filepath.Clean(current) != dir {
		return "", nil
	}
	if local, err := store.LegacyDatabasePath(dir); err != nil || local != "" {
		return "", err
	}
	legacy, err := previousDefaultDatabase(current)
	if err != nil || legacy == "" {
		return legacy, err
	}
	marker := filepath.Join(dir, ".profile-files-"+filepath.Base(legacy))
	if _, err := os.Stat(marker); err == nil {
		return legacy, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", err
	}
	oldDir := filepath.Dir(legacy)
	for _, name := range []string{"settings.json", "layout.json", "extensions.json", "board.json", "artifacts", "wallpapers", "workflows", "nodes", "extensions"} {
		if err := copyProfileEntry(oldDir, dir, name); err != nil {
			return "", fmt.Errorf("restore %s from %s: %w", name, oldDir, err)
		}
	}
	if err := os.WriteFile(marker, nil, 0600); err != nil {
		return "", err
	}
	return legacy, nil
}

func copyProfileEntry(src, dst, name string) error {
	root := filepath.Join(src, name)
	if _, err := os.Lstat(root); errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	return filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() || !entry.Type().IsRegular() {
			return nil
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		return copyMissingProfileFile(path, filepath.Join(dst, rel))
	})
}

func copyMissingProfileFile(src, dst string) error {
	if _, err := os.Lstat(dst); err == nil {
		return nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	input, err := os.Open(src)
	if err != nil {
		return err
	}
	defer input.Close()
	parent := filepath.Dir(dst)
	if err := os.MkdirAll(parent, 0700); err != nil {
		return err
	}
	output, err := os.CreateTemp(parent, ".profile-file-")
	if err != nil {
		return err
	}
	defer os.Remove(output.Name())
	_, err = io.Copy(output, input)
	if err = errors.Join(err, output.Sync(), output.Close()); err != nil {
		return err
	}
	// Publish the completed file atomically without replacing a new setting.
	if err := os.Link(output.Name(), dst); !errors.Is(err, os.ErrExist) {
		return err
	}
	return nil
}
