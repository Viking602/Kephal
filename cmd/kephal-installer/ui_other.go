//go:build !windows

package main

import (
	"fmt"
	"os"

	"kephal/internal/installerpkg"
)

func runInstall(exePath string, opts installOptions) error {
	targetDir := opts.installDir
	if targetDir == "" {
		targetDir = defaultInstallDir()
	}
	stats, err := installerpkg.VerifyAndExtract(exePath, targetDir, nil)
	if err != nil {
		return err
	}
	fmt.Printf("Extracted %d files (%d bytes) to %s\n", stats.FilesExtracted, stats.BytesExtracted, targetDir)
	return nil
}

func runUninstall(targetDir string, _ bool) error {
	return fmt.Errorf("uninstall is only supported on Windows (target: %s)", targetDir)
}

func reportFatal(_ bool, title string, err error) {
	fmt.Fprintf(os.Stderr, "%s: %v\n", title, err)
}
