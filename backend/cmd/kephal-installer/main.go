package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"kephal/internal/buildinfo"
	"kephal/internal/installerpkg"
)

type installOptions struct {
	installDir  string
	silent      bool
	extractOnly bool
	noLaunch    bool
	noShortcuts bool
	uninstall   bool
}

func main() {
	// Support Windows /S silent convention alongside standard -silent / --silent flags.
	rawArgs := make([]string, 0, len(os.Args)-1)
	for _, a := range os.Args[1:] {
		if strings.EqualFold(a, "/S") || strings.EqualFold(a, "/SILENT") {
			rawArgs = append(rawArgs, "-silent")
		} else {
			rawArgs = append(rawArgs, a)
		}
	}

	fs := flag.NewFlagSet("kephal-installer", flag.ContinueOnError)
	packMode := fs.Bool("pack", false, "pack stub + source directory into a single-file installer")
	packStub := fs.String("stub", "", "path to compiled installer stub binary")
	packSrc := fs.String("src", "", "directory containing application and bundled browser engine files")
	packOut := fs.String("out", "", "output single-file installer path")
	verifyMode := fs.Bool("verify", false, "verify embedded payload SHA-256 and exit")

	var opts installOptions
	fs.StringVar(&opts.installDir, "dir", "", "installation directory")
	fs.BoolVar(&opts.silent, "silent", false, "run installation non-interactively")
	fs.BoolVar(&opts.extractOnly, "extract-only", false, "extract all contents to -dir without creating shortcuts or registry entries")
	fs.BoolVar(&opts.noLaunch, "no-launch", false, "do not launch Kephal after installing")
	fs.BoolVar(&opts.noShortcuts, "no-shortcuts", false, "do not create Start Menu or Desktop shortcuts")
	fs.BoolVar(&opts.uninstall, "uninstall", false, "uninstall Kephal from the current directory")

	if err := fs.Parse(rawArgs); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}

	if *packMode {
		if *packStub == "" || *packSrc == "" || *packOut == "" {
			fmt.Fprintln(os.Stderr, "usage: kephal-installer -pack -stub <exe> -src <dir> -out <setup.exe>")
			os.Exit(2)
		}
		stats, err := installerpkg.Pack(*packStub, *packSrc, *packOut)
		if err != nil {
			fmt.Fprintf(os.Stderr, "pack failed: %v\n", err)
			os.Exit(1)
		}
		fmt.Printf("Packed %s: files=%d stub=%d raw=%d compressed=%d total=%d sha256=%s\n",
			*packOut, stats.FileCount, stats.StubBytes, stats.RawBytes, stats.CompressedBytes, stats.TotalBytes, stats.PayloadSHA256Hex)
		return
	}

	exePath, err := os.Executable()
	if err != nil {
		reportFatal(opts.silent, "无法定位安装程序路径", err)
		os.Exit(1)
	}

	if *verifyMode {
		tr, err := installerpkg.VerifyPayload(exePath)
		if err != nil {
			fmt.Fprintf(os.Stderr, "verify failed: %v\n", err)
			os.Exit(1)
		}
		fmt.Printf("OK offset=%d compressed=%d raw=%d\n", tr.PayloadOffset, tr.PayloadLen, tr.UncompressedBytes)
		return
	}

	if opts.uninstall {
		targetDir := opts.installDir
		if strings.TrimSpace(targetDir) == "" {
			targetDir = filepath.Dir(exePath)
		}
		if err := runUninstall(targetDir, opts.silent); err != nil {
			reportFatal(opts.silent, buildinfo.AppTitle()+" 卸载失败", err)
			os.Exit(1)
		}
		return
	}

	if err := runInstall(exePath, opts); err != nil {
		reportFatal(opts.silent, buildinfo.AppTitle()+" 安装失败", err)
		os.Exit(1)
	}
}

func appExeName() string {
	return buildinfo.BinaryBaseName() + ".exe"
}

func defaultInstallDir() string {
	if local := strings.TrimSpace(os.Getenv("LOCALAPPDATA")); local != "" {
		return filepath.Join(local, "Programs", buildinfo.AppTitle())
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, "AppData", "Local", "Programs", buildinfo.AppTitle())
	}
	return filepath.Join(".", buildinfo.AppTitle())
}
