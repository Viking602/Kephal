package tern

import (
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"unicode/utf16"

	"vortex/internal/domain"
	"vortex/internal/platform"
)

// ResolvedShell describes a concrete shell binary and its command syntax dialect.
type ResolvedShell struct {
	ID      string   // canonical ID (pwsh, powershell, git-bash, cmd, wsl, nushell, zsh, bash, fish, sh, custom)
	Label   string   // friendly display label
	Path    string   // resolved executable path
	Dialect string   // "pwsh" | "cmd" | "wsl" | "nu" | "posix"
	Extra   []string // optional extra args for custom shells
}

// DetectShellOptions probes the local host for available shells in display order.
func DetectShellOptions(cfg domain.CLITerminalConfig) []domain.CLIShellOption {
	cfg = domain.NormalizeCLITerminalConfig(cfg)
	autoShell := ResolveShell(domain.CLITerminalConfig{Shell: domain.CLIShellAuto})
	opts := []domain.CLIShellOption{
		{
			ID:        domain.CLIShellAuto,
			Name:      "System Default (" + autoShell.Label + ")",
			NameZH:    "系统默认（" + autoShell.Label + "）",
			Available: true,
			Path:      autoShell.Path,
		},
	}

	if runtime.GOOS == "windows" {
		if p := findExecutable("pwsh.exe"); p != "" {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellPwsh, Name: "PowerShell 7 (pwsh)", NameZH: "PowerShell 7 (pwsh)", Available: true, Path: p})
		} else {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellPwsh, Name: "PowerShell 7 (pwsh)", NameZH: "PowerShell 7 (pwsh)", Available: false})
		}
		if p := findWindowsPowerShell(); p != "" {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellPowerShell, Name: "Windows PowerShell", NameZH: "Windows PowerShell", Available: true, Path: p})
		}
		if p := findGitBash(); p != "" {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellGitBash, Name: "Git Bash", NameZH: "Git Bash", Available: true, Path: p})
		} else {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellGitBash, Name: "Git Bash", NameZH: "Git Bash", Available: false})
		}
		if p := findWindowsCMD(); p != "" {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellCMD, Name: "Command Prompt (cmd)", NameZH: "命令提示符 (CMD)", Available: true, Path: p})
		}
		if p := findExecutable("wsl.exe"); p != "" {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellWSL, Name: "WSL", NameZH: "WSL (Linux 子系统)", Available: true, Path: p})
		}
		if p := findNushell(); p != "" || cfg.Shell == domain.CLIShellNushell {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellNushell, Name: "Nushell (nu)", NameZH: "Nushell (nu)", Available: p != "", Path: p})
		}
	} else {
		for _, item := range []struct {
			id, name, nameZH string
			bins             []string
		}{
			{domain.CLIShellZsh, "Zsh", "Zsh", []string{"zsh", "/bin/zsh", "/usr/bin/zsh", "/opt/homebrew/bin/zsh"}},
			{domain.CLIShellBash, "Bash", "Bash", []string{"bash", "/bin/bash", "/usr/bin/bash", "/opt/homebrew/bin/bash"}},
			{domain.CLIShellFish, "Fish", "Fish", []string{"fish", "/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"}},
			{domain.CLIShellSh, "POSIX sh", "POSIX sh", []string{"/bin/sh", "sh"}},
		} {
			p := findExecutable(item.bins...)
			opts = append(opts, domain.CLIShellOption{
				ID:        item.id,
				Name:      item.name,
				NameZH:    item.nameZH,
				Available: p != "",
				Path:      p,
			})
		}
		if p := findNushell(); p != "" || cfg.Shell == domain.CLIShellNushell {
			opts = append(opts, domain.CLIShellOption{ID: domain.CLIShellNushell, Name: "Nushell (nu)", NameZH: "Nushell (nu)", Available: p != "", Path: p})
		}
	}

	customAvail := cfg.CustomShellPath != "" && (pathExistsFile(cfg.CustomShellPath) || findExecutable(cfg.CustomShellPath) != "")
	opts = append(opts, domain.CLIShellOption{
		ID:        domain.CLIShellCustom,
		Name:      "Custom Shell",
		NameZH:    "自定义 Shell",
		Available: customAvail || cfg.Shell == domain.CLIShellCustom,
		Path:      cfg.CustomShellPath,
	})
	return opts
}

// DetectTerminalHostOptions probes the host OS for supported managed terminal programs.
func DetectTerminalHostOptions(cfg domain.CLITerminalConfig) []domain.CLITerminalHostOption {
	cfg = domain.NormalizeCLITerminalConfig(cfg)
	ternPath := ResolveTernBinary(cfg.TernPath)

	opts := []domain.CLITerminalHostOption{
		{
			ID:        domain.CLITermHostBuiltin,
			Name:      "Built-in Ghostty VT",
			NameZH:    "内置 Ghostty VT 终端",
			Desc:      "Native GPU-accelerated multi-tab PTY embedded inside Vortex (zero external setup).",
			DescZH:    "Vortex 原生内嵌 GPU 多标签终端，免外部配置、全平台开箱即用。",
			Kind:      "builtin",
			Available: true,
			Path:      "embedded",
		},
		{
			ID:        domain.CLITermHostTern,
			Name:      "Tern Daemon",
			NameZH:    "Tern 持久化终端",
			Desc:      "Persistent background Tern session daemon embedded via WebView portal.",
			DescZH:    "托管到宿主机 Tern 持久化会话守护进程，并通过内嵌视口实时同步。",
			Kind:      "tern",
			Available: ternPath != "",
			Path:      ternPath,
		},
	}

	if runtime.GOOS == "windows" {
		wtPath := findWindowsTerminal()
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostWT,
			Name:      "Windows Terminal",
			NameZH:    "Windows Terminal",
			Desc:      "Launch managed Agent tabs inside Windows Terminal (wt.exe).",
			DescZH:    "托管启动到 Windows Terminal (wt.exe) 标签页。",
			Kind:      "external",
			Available: wtPath != "",
			Path:      wtPath,
		})
		wezPath := findExecutable("wezterm.exe")
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostWezTerm,
			Name:      "WezTerm",
			NameZH:    "WezTerm",
			Desc:      "Launch managed Agent sessions in WezTerm.",
			DescZH:    "托管启动到 WezTerm 终端窗口。",
			Kind:      "external",
			Available: wezPath != "",
			Path:      wezPath,
		})
		alacPath := findExecutable("alacritty.exe")
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostAlacritty,
			Name:      "Alacritty",
			NameZH:    "Alacritty",
			Desc:      "Launch managed Agent sessions in Alacritty.",
			DescZH:    "托管启动到 Alacritty 终端窗口。",
			Kind:      "external",
			Available: alacPath != "",
			Path:      alacPath,
		})
		psPath := findExecutable("pwsh.exe")
		if psPath == "" {
			psPath = findWindowsPowerShell()
		}
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostPowerShell,
			Name:      "System Console Window",
			NameZH:    "独立系统控制台窗口",
			Desc:      "Open each Agent session in a standalone native Windows console window.",
			DescZH:    "以独立原生控制台窗口托管启动每个 Agent 会话。",
			Kind:      "external",
			Available: psPath != "",
			Path:      psPath,
		})
	} else if runtime.GOOS == "darwin" {
		ghosttyPath := findMacAppOrBin("Ghostty", "ghostty")
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostGhostty,
			Name:      "Ghostty",
			NameZH:    "Ghostty",
			Desc:      "Launch managed Agent sessions in Ghostty.app.",
			DescZH:    "托管启动到 Ghostty 应用窗口。",
			Kind:      "external",
			Available: ghosttyPath != "",
			Path:      ghosttyPath,
		})
		itermPath := findMacAppOrBin("iTerm", "iTerm2")
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostITerm2,
			Name:      "iTerm2",
			NameZH:    "iTerm2",
			Desc:      "Launch managed Agent tabs in iTerm2.",
			DescZH:    "托管启动到 iTerm2 标签页。",
			Kind:      "external",
			Available: itermPath != "",
			Path:      itermPath,
		})
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostAppleTerm,
			Name:      "Terminal.app",
			NameZH:    "macOS 终端 (Terminal)",
			Desc:      "Launch managed Agent sessions in macOS Terminal.app.",
			DescZH:    "托管启动到 macOS 系统终端。",
			Kind:      "external",
			Available: true,
			Path:      "/System/Applications/Utilities/Terminal.app",
		})
		wezPath := findMacAppOrBin("WezTerm", "wezterm")
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostWezTerm,
			Name:      "WezTerm",
			NameZH:    "WezTerm",
			Desc:      "Launch managed Agent sessions in WezTerm.",
			DescZH:    "托管启动到 WezTerm 终端窗口。",
			Kind:      "external",
			Available: wezPath != "",
			Path:      wezPath,
		})
		kittyPath := findMacAppOrBin("kitty", "kitty")
		opts = append(opts, domain.CLITerminalHostOption{
			ID:        domain.CLITermHostKitty,
			Name:      "Kitty",
			NameZH:    "Kitty",
			Desc:      "Launch managed Agent sessions in Kitty.",
			DescZH:    "托管启动到 Kitty 终端窗口。",
			Kind:      "external",
			Available: kittyPath != "",
			Path:      kittyPath,
		})
	} else {
		for _, item := range []struct {
			id, name, desc, descZH string
			bins                   []string
		}{
			{domain.CLITermHostGhostty, "Ghostty", "Launch managed Agent sessions in Ghostty.", "托管启动到 Ghostty 终端。", []string{"ghostty"}},
			{domain.CLITermHostWezTerm, "WezTerm", "Launch managed Agent sessions in WezTerm.", "托管启动到 WezTerm 终端。", []string{"wezterm"}},
			{domain.CLITermHostKitty, "Kitty", "Launch managed Agent sessions in Kitty.", "托管启动到 Kitty 终端。", []string{"kitty"}},
			{domain.CLITermHostAlacritty, "Alacritty", "Launch managed Agent sessions in Alacritty.", "托管启动到 Alacritty 终端。", []string{"alacritty"}},
		} {
			p := findExecutable(item.bins...)
			opts = append(opts, domain.CLITerminalHostOption{
				ID:        item.id,
				Name:      item.name,
				NameZH:    item.name,
				Desc:      item.desc,
				DescZH:    item.descZH,
				Kind:      "external",
				Available: p != "",
				Path:      p,
			})
		}
	}

	customPath := cfg.CustomHostPath
	customAvail := customPath != "" && (pathExistsFile(customPath) || findExecutable(customPath) != "")
	opts = append(opts, domain.CLITerminalHostOption{
		ID:        domain.CLITermHostCustom,
		Name:      "Custom Terminal Program",
		NameZH:    "自定义托管终端程序",
		Desc:      "Specify any local terminal executable and launch argument template.",
		DescZH:    "自定义任意本机终端可执行文件路径与启动参数模板。",
		Kind:      "external",
		Available: customAvail || cfg.Host == domain.CLITermHostCustom,
		Path:      customPath,
	})
	return opts
}

// ResolveShell returns the concrete shell executable and syntax dialect for cfg.
func ResolveShell(cfg domain.CLITerminalConfig) ResolvedShell {
	cfg = domain.NormalizeCLITerminalConfig(cfg)
	switch cfg.Shell {
	case domain.CLIShellCustom:
		if p := resolveCandidate(cfg.CustomShellPath); p != "" {
			return ResolvedShell{
				ID:      domain.CLIShellCustom,
				Label:   filepath.Base(p),
				Path:    p,
				Dialect: inferShellDialect(p),
				Extra:   splitSimpleArgs(cfg.CustomShellArgs),
			}
		}
	case domain.CLIShellPwsh:
		if p := findExecutable("pwsh.exe", "pwsh"); p != "" {
			return ResolvedShell{ID: domain.CLIShellPwsh, Label: "PowerShell 7", Path: p, Dialect: "pwsh"}
		}
	case domain.CLIShellPowerShell:
		if p := findWindowsPowerShell(); p != "" {
			return ResolvedShell{ID: domain.CLIShellPowerShell, Label: "Windows PowerShell", Path: p, Dialect: "pwsh"}
		}
	case domain.CLIShellGitBash:
		if p := findGitBash(); p != "" {
			return ResolvedShell{ID: domain.CLIShellGitBash, Label: "Git Bash", Path: p, Dialect: "posix"}
		}
	case domain.CLIShellCMD:
		if p := findWindowsCMD(); p != "" {
			return ResolvedShell{ID: domain.CLIShellCMD, Label: "CMD", Path: p, Dialect: "cmd"}
		}
	case domain.CLIShellWSL:
		if p := findExecutable("wsl.exe"); p != "" {
			return ResolvedShell{ID: domain.CLIShellWSL, Label: "WSL", Path: p, Dialect: "wsl"}
		}
	case domain.CLIShellNushell:
		if p := findNushell(); p != "" {
			return ResolvedShell{ID: domain.CLIShellNushell, Label: "Nushell", Path: p, Dialect: "nu"}
		}
	case domain.CLIShellZsh:
		if p := findExecutable("zsh", "/bin/zsh", "/usr/bin/zsh", "/opt/homebrew/bin/zsh"); p != "" {
			return ResolvedShell{ID: domain.CLIShellZsh, Label: "Zsh", Path: p, Dialect: "posix"}
		}
	case domain.CLIShellBash:
		if p := findExecutable("bash", "/bin/bash", "/usr/bin/bash", "/opt/homebrew/bin/bash"); p != "" {
			return ResolvedShell{ID: domain.CLIShellBash, Label: "Bash", Path: p, Dialect: "posix"}
		}
	case domain.CLIShellFish:
		if p := findExecutable("fish", "/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"); p != "" {
			return ResolvedShell{ID: domain.CLIShellFish, Label: "Fish", Path: p, Dialect: "posix"}
		}
	case domain.CLIShellSh:
		if p := findExecutable("/bin/sh", "sh"); p != "" {
			return ResolvedShell{ID: domain.CLIShellSh, Label: "sh", Path: p, Dialect: "posix"}
		}
	}

	// Auto / fallback resolution per OS.
	if runtime.GOOS == "windows" {
		if p := findExecutable("pwsh.exe"); p != "" {
			return ResolvedShell{ID: domain.CLIShellPwsh, Label: "PowerShell 7", Path: p, Dialect: "pwsh"}
		}
		if p := findWindowsPowerShell(); p != "" {
			return ResolvedShell{ID: domain.CLIShellPowerShell, Label: "Windows PowerShell", Path: p, Dialect: "pwsh"}
		}
		if p := findWindowsCMD(); p != "" {
			return ResolvedShell{ID: domain.CLIShellCMD, Label: "CMD", Path: p, Dialect: "cmd"}
		}
		return ResolvedShell{ID: domain.CLIShellPowerShell, Label: "PowerShell", Path: "powershell.exe", Dialect: "pwsh"}
	}
	if envShell := strings.TrimSpace(os.Getenv("SHELL")); envShell != "" {
		base := filepath.Base(envShell)
		return ResolvedShell{ID: strings.ToLower(base), Label: base, Path: envShell, Dialect: inferShellDialect(envShell)}
	}
	if runtime.GOOS == "darwin" {
		if p := findExecutable("/bin/zsh", "zsh"); p != "" {
			return ResolvedShell{ID: domain.CLIShellZsh, Label: "Zsh", Path: p, Dialect: "posix"}
		}
	}
	if p := findExecutable("/bin/bash", "bash", "/bin/sh", "sh"); p != "" {
		base := filepath.Base(p)
		return ResolvedShell{ID: strings.ToLower(base), Label: base, Path: p, Dialect: "posix"}
	}
	return ResolvedShell{ID: domain.CLIShellSh, Label: "sh", Path: "/bin/sh", Dialect: "posix"}
}

// BuildPlainShellCommand builds the argv to start an interactive login shell using cfg.
func BuildPlainShellCommand(cfg domain.CLITerminalConfig) []string {
	sh := ResolveShell(cfg)
	if sh.Path == "" {
		return nil
	}
	args := []string{sh.Path}
	if len(sh.Extra) > 0 {
		args = append(args, sh.Extra...)
		return args
	}
	switch sh.Dialect {
	case "pwsh":
		args = append(args, "-NoLogo")
	case "posix", "nu":
		args = append(args, "-l")
	}
	return args
}

// BuildAgentCommand constructs a cross-platform shell command to launch an Agent CLI
// (`claude`, `codex`, `agy`) or interactive shell (`shell`) using the user's selected shell.
func BuildAgentCommand(kind, taskFile, initialPrompt string, cfg domain.CLITerminalConfig) []string {
	return buildAgentCommandWithShell(kind, taskFile, initialPrompt, ResolveShell(cfg))
}

func buildAgentCommandWithShell(kind, taskFile, initialPrompt string, sh ResolvedShell) []string {
	kind = strings.ToLower(strings.TrimSpace(kind))
	effPrompt := strings.TrimSpace(initialPrompt)
	if effPrompt == "" && strings.TrimSpace(taskFile) != "" {
		effPrompt = fmt.Sprintf("请先阅读任务契约文件 %s ，确认目标、沙盒边界与验收标准后立即开始执行。", taskFile)
	}

	switch sh.Dialect {
	case "pwsh":
		return buildPowerShellAgentCommand(sh, kind, taskFile, effPrompt)
	case "cmd":
		return buildCMDAgentCommand(sh, kind, taskFile, effPrompt)
	case "wsl":
		inner := buildPosixScript(kind, taskFile, effPrompt, "sh")
		if kind == "shell" && effPrompt == "" && strings.TrimSpace(taskFile) == "" {
			return []string{sh.Path}
		}
		return []string{sh.Path, "--", "sh", "-lc", inner}
	case "nu":
		return buildNushellAgentCommand(sh, kind, taskFile, effPrompt)
	default:
		return buildPosixAgentCommand(sh, kind, taskFile, effPrompt)
	}
}

// BuildTernLaunchCommand constructs the `-- COMMAND...` tokens passed to `tern new session/tab`
// when Tern's block shell is already configured to `sh.Path` via `TERN_CONFIG_DIR/settings.json`.
// Returning nil omits `--` so Tern spawns a pure native interactive `sh.Path` directly.
func BuildTernLaunchCommand(kind, taskFile, initialPrompt string, sh ResolvedShell) []string {
	kind = strings.ToLower(strings.TrimSpace(kind))
	effPrompt := strings.TrimSpace(initialPrompt)
	if effPrompt == "" && strings.TrimSpace(taskFile) != "" {
		effPrompt = fmt.Sprintf("请先阅读任务契约文件 %s ，确认目标、沙盒边界与验收标准后立即开始执行。", taskFile)
	}
	if (kind == "" || kind == "shell") && effPrompt == "" && strings.TrimSpace(taskFile) == "" && len(sh.Extra) == 0 {
		return nil
	}

	switch sh.Dialect {
	case "pwsh":
		script := buildPowerShellScript(sh, kind, taskFile, effPrompt)
		var b strings.Builder
		fmt.Fprintf(&b, "& %s -NoLogo -NoExit", psSingleQuote(sh.Path))
		for _, ex := range sh.Extra {
			if strings.TrimSpace(ex) != "" {
				fmt.Fprintf(&b, " %s", psSingleQuote(ex))
			}
		}
		if script != "" {
			fmt.Fprintf(&b, " -EncodedCommand %s", encodePowerShellUTF16LE(script))
		}
		return []string{b.String()}
	case "cmd":
		expr := buildCMDScript(kind, effPrompt)
		if expr == "" {
			return nil
		}
		return []string{`cmd /K "` + expr + `"`}
	case "nu":
		return []string{buildNushellScript(kind, taskFile, effPrompt, sh.Path)}
	case "wsl":
		inner := buildPosixScript(kind, taskFile, effPrompt, "sh")
		b64 := base64.StdEncoding.EncodeToString([]byte(inner))
		// Tern splits WSL command tokens on spaces before `--shell-type login --`; keep the
		// script argument completely space-free using ${IFS} so sh -lc decodes it losslessly.
		return []string{"sh", "-lc", fmt.Sprintf(`eval${IFS}"$(printf${IFS}%%s${IFS}%s|base64${IFS}-d)"`, b64)}
	default:
		if strings.Contains(strings.ToLower(filepath.Base(sh.Path)), "fish") {
			return []string{buildFishScript(kind, taskFile, effPrompt, sh.Path)}
		}
		return []string{buildPosixScript(kind, taskFile, effPrompt, sh.Path)}
	}
}

func encodePowerShellUTF16LE(script string) string {
	u16 := utf16.Encode([]rune(script))
	buf := make([]byte, len(u16)*2)
	for i, v := range u16 {
		binary.LittleEndian.PutUint16(buf[i*2:], v)
	}
	return base64.StdEncoding.EncodeToString(buf)
}

func psSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "''") + "'"
}

func buildPowerShellScript(sh ResolvedShell, kind, taskFile, effPrompt string) string {
	if kind == "" || kind == "shell" {
		if effPrompt == "" && strings.TrimSpace(taskFile) == "" {
			return ""
		}
		return fmt.Sprintf("Write-Host '[Vortex · Shell]' -ForegroundColor Cyan; %s", effPrompt)
	}

	var binName, invokeExpr string
	switch kind {
	case "claude":
		binName = "claude"
		if effPrompt != "" {
			invokeExpr = "& claude " + psSingleQuote(effPrompt)
		} else {
			invokeExpr = "& claude"
		}
	case "codex":
		binName = "codex"
		if effPrompt != "" {
			invokeExpr = "& codex " + psSingleQuote(effPrompt)
		} else {
			invokeExpr = "& codex"
		}
	case "agy":
		binName = "agy"
		if effPrompt != "" {
			invokeExpr = "& agy -i " + psSingleQuote(effPrompt)
		} else {
			invokeExpr = "& agy"
		}
	default:
		return ""
	}

	var sb strings.Builder
	fmt.Fprintf(&sb, "Write-Host '[Vortex · %s CLI]  (%s)' -ForegroundColor Cyan; ", strings.ToUpper(kind), sh.Label)
	if taskFile != "" {
		fmt.Fprintf(&sb, "if (Test-Path %s) { Write-Host ('Contract: ' + %s) -ForegroundColor Yellow }; ", psSingleQuote(taskFile), psSingleQuote(taskFile))
	}
	fmt.Fprintf(&sb, "if (Get-Command %s -ErrorAction SilentlyContinue) { %s } else { Write-Host '%s 未在 PATH 中找到，已降级进入本地 Shell。' -ForegroundColor Yellow }", binName, invokeExpr, binName)
	return sb.String()
}

func buildPowerShellAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	script := buildPowerShellScript(sh, kind, taskFile, effPrompt)
	if script == "" {
		return append([]string{sh.Path, "-NoLogo"}, sh.Extra...)
	}
	args := append([]string{sh.Path, "-NoLogo", "-NoExit"}, sh.Extra...)
	return append(args, "-Command", script)
}

func cmdDoubleQuote(s string) string {
	return `"` + strings.ReplaceAll(s, `"`, `\"`) + `"`
}

func buildCMDScript(kind, effPrompt string) string {
	if kind == "" || kind == "shell" {
		return effPrompt
	}
	var binName, invokeExpr string
	switch kind {
	case "claude":
		binName = "claude"
		if effPrompt != "" {
			invokeExpr = "claude " + cmdDoubleQuote(effPrompt)
		} else {
			invokeExpr = "claude"
		}
	case "codex":
		binName = "codex"
		if effPrompt != "" {
			invokeExpr = "codex " + cmdDoubleQuote(effPrompt)
		} else {
			invokeExpr = "codex"
		}
	case "agy":
		binName = "agy"
		if effPrompt != "" {
			invokeExpr = "agy -i " + cmdDoubleQuote(effPrompt)
		} else {
			invokeExpr = "agy"
		}
	default:
		return ""
	}
	return fmt.Sprintf("echo [Vortex - %s CLI] && (where %s >nul 2>nul && %s || echo %s not found in PATH)", strings.ToUpper(kind), binName, invokeExpr, binName)
}

func buildCMDAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	expr := buildCMDScript(kind, effPrompt)
	if expr == "" {
		return append([]string{sh.Path}, sh.Extra...)
	}
	return append(append([]string{sh.Path}, sh.Extra...), "/K", expr)
}

func nuQuote(s string) string {
	if !strings.ContainsRune(s, '\'') && !strings.ContainsAny(s, "\r\n") {
		return "'" + s + "'"
	}
	r := strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`, "\r", `\r`, "\t", `\t`)
	return `"` + r.Replace(s) + `"`
}

func buildNushellScript(kind, taskFile, effPrompt, shellPath string) string {
	if kind == "" || kind == "shell" {
		var sb strings.Builder
		sb.WriteString("print '[Vortex · Shell]'; ")
		if effPrompt != "" {
			fmt.Fprintf(&sb, "%s; ", effPrompt)
		}
		fmt.Fprintf(&sb, "^%s -l", nuQuote(shellPath))
		return sb.String()
	}

	var binName, invokeExpr string
	switch kind {
	case "claude":
		binName = "claude"
		if effPrompt != "" {
			invokeExpr = "^claude " + nuQuote(effPrompt)
		} else {
			invokeExpr = "^claude"
		}
	case "codex":
		binName = "codex"
		if effPrompt != "" {
			invokeExpr = "^codex " + nuQuote(effPrompt)
		} else {
			invokeExpr = "^codex"
		}
	case "agy":
		binName = "agy"
		if effPrompt != "" {
			invokeExpr = "^agy -i " + nuQuote(effPrompt)
		} else {
			invokeExpr = "^agy"
		}
	default:
		return fmt.Sprintf("^%s -l", nuQuote(shellPath))
	}

	var sb strings.Builder
	fmt.Fprintf(&sb, "print %s; ", nuQuote(fmt.Sprintf("[Vortex · %s CLI]  (Nushell)", strings.ToUpper(kind))))
	if taskFile != "" {
		fmt.Fprintf(&sb, "if (%s | path exists) { print %s }; ", nuQuote(taskFile), nuQuote("Contract: "+taskFile))
	}
	fmt.Fprintf(&sb, "if (which %s | is-not-empty) { %s } else { print %s }; ^%s -l",
		binName, invokeExpr, nuQuote(binName+" 未在 PATH 中找到，已降级进入本地 Shell。"), nuQuote(shellPath))
	return sb.String()
}

func buildNushellAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	if (kind == "" || kind == "shell") && effPrompt == "" && strings.TrimSpace(taskFile) == "" {
		if len(sh.Extra) > 0 {
			return append([]string{sh.Path}, sh.Extra...)
		}
		return []string{sh.Path, "-l"}
	}
	args := append([]string{sh.Path}, sh.Extra...)
	return append(args, "-l", "-c", buildNushellScript(kind, taskFile, effPrompt, sh.Path))
}

func buildFishScript(kind, taskFile, effPrompt, shellPath string) string {
	if kind == "" || kind == "shell" {
		if effPrompt != "" {
			return fmt.Sprintf("%s; exec %s -l", effPrompt, shellQuote(shellPath))
		}
		return "exec " + shellQuote(shellPath) + " -l"
	}
	var binName, execExpr string
	switch kind {
	case "claude":
		binName = "claude"
		if effPrompt != "" {
			execExpr = "exec claude " + shellQuote(effPrompt)
		} else {
			execExpr = "exec claude"
		}
	case "codex":
		binName = "codex"
		if effPrompt != "" {
			execExpr = "exec codex " + shellQuote(effPrompt)
		} else {
			execExpr = "exec codex"
		}
	case "agy":
		binName = "agy"
		if effPrompt != "" {
			execExpr = "exec agy -i " + shellQuote(effPrompt)
		} else {
			execExpr = "exec agy"
		}
	default:
		return "exec " + shellQuote(shellPath) + " -l"
	}
	return fmt.Sprintf("if type -q %s; %s; else; echo %s; exec %s -l; end",
		binName, execExpr, shellQuote(binName+" 未在 PATH 中找到，已降级进入本地 Shell。"), shellQuote(shellPath))
}

func buildPosixAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	if (kind == "" || kind == "shell") && effPrompt == "" && strings.TrimSpace(taskFile) == "" {
		if len(sh.Extra) > 0 {
			return append([]string{sh.Path}, sh.Extra...)
		}
		return []string{sh.Path, "-l"}
	}
	script := buildPosixScript(kind, taskFile, effPrompt, sh.Path)
	args := append([]string{sh.Path}, sh.Extra...)
	if strings.Contains(strings.ToLower(filepath.Base(sh.Path)), "fish") {
		return append(args, "-l", "-c", script)
	}
	return append(args, "-lc", script)
}

func buildPosixScript(kind, taskFile, effPrompt, shellPath string) string {
	if kind == "" || kind == "shell" {
		var sb strings.Builder
		fmt.Fprintf(&sb, "printf '\\033[1;36m[Vortex · Shell]\\033[0m\\n'; ")
		if effPrompt != "" {
			fmt.Fprintf(&sb, "%s; ", effPrompt)
		}
		fmt.Fprintf(&sb, "exec %s -l", shellQuote(shellPath))
		return sb.String()
	}

	var binName, execExpr string
	switch kind {
	case "claude":
		binName = "claude"
		if effPrompt != "" {
			execExpr = "exec claude " + shellQuote(effPrompt)
		} else {
			execExpr = "exec claude"
		}
	case "codex":
		binName = "codex"
		if effPrompt != "" {
			execExpr = "exec codex " + shellQuote(effPrompt)
		} else {
			execExpr = "exec codex"
		}
	case "agy":
		binName = "agy"
		if effPrompt != "" {
			execExpr = "exec agy -i " + shellQuote(effPrompt)
		} else {
			execExpr = "exec agy"
		}
	default:
		return "exec " + shellQuote(shellPath) + " -l"
	}

	var script strings.Builder
	fmt.Fprintf(&script, "printf '\\033[1;36m[Vortex · %s CLI]\\033[0m  cwd: %s\\n'; ", strings.ToUpper(kind), cwdHint(taskFile))
	if taskFile != "" {
		fmt.Fprintf(&script, "if [ -f %s ]; then printf '\\033[0;33mContract: %s\\033[0m\\n'; fi; ", shellQuote(taskFile), taskFile)
	}
	fmt.Fprintf(&script, "if command -v %s >/dev/null 2>&1; then %s; else printf '\\033[1;33m%s 未在 PATH 中找到，已降级进入本地 Shell。\\033[0m\\n'; exec %s -l; fi", binName, execExpr, binName, shellQuote(shellPath))
	return script.String()
}

// ResolveTernBinary locates the host Tern CLI binary checking custom override, env var,
// PATH, and known per-OS install locations (including Windows `%LOCALAPPDATA%\Programs\Tern`).
func ResolveTernBinary(customPath string) string {
	if p := resolveCandidate(customPath); p != "" {
		return p
	}
	if env := strings.TrimSpace(os.Getenv("VORTEX_TERN")); env != "" {
		if p := resolveCandidate(env); p != "" {
			return p
		}
		return env
	}
	if runtime.GOOS == "windows" {
		if local := os.Getenv("LOCALAPPDATA"); local != "" {
			for _, name := range []string{"tern.com", "tern.exe"} {
				cand := filepath.Join(local, "Programs", "Tern", name)
				if pathExistsFile(cand) {
					return cand
				}
			}
		}
		if p := findExecutable("tern.com", "tern.exe"); p != "" {
			return p
		}
		return ""
	}
	if p := findExecutable("tern"); p != "" {
		return p
	}
	if runtime.GOOS == "darwin" {
		for _, root := range macAppRoots() {
			cand := filepath.Join(root, "Tern.app", "Contents", "MacOS", "tern")
			if pathExistsExecutable(cand) {
				return cand
			}
		}
	}
	return ""
}

// BuildLaunchPreview returns a human-readable single-line command preview for Settings.
func BuildLaunchPreview(cfg domain.CLITerminalConfig) string {
	cfg = domain.NormalizeCLITerminalConfig(cfg)
	sh := ResolveShell(cfg)
	switch cfg.Host {
	case domain.CLITermHostBuiltin:
		return fmt.Sprintf("[Built-in Ghostty VT] %s (%s)", sh.Label, sh.Path)
	case domain.CLITermHostTern:
		bin := ResolveTernBinary(cfg.TernPath)
		if bin == "" {
			bin = "tern"
		}
		return fmt.Sprintf("TERN_CONFIG_DIR(shell=%s) %s new tab vortex-agents --cwd <cwd>", sh.Path, filepath.Base(bin))
	case domain.CLITermHostWT:
		return fmt.Sprintf("wt.exe -w 0 new-tab -d <cwd> -- %s", sh.Path)
	case domain.CLITermHostWezTerm:
		return fmt.Sprintf("wezterm start --cwd <cwd> -- %s", sh.Path)
	case domain.CLITermHostAlacritty:
		return fmt.Sprintf("alacritty --working-directory <cwd> -e %s", sh.Path)
	case domain.CLITermHostKitty:
		return fmt.Sprintf("kitty --directory <cwd> %s", sh.Path)
	case domain.CLITermHostGhostty:
		return fmt.Sprintf("ghostty --working-directory=<cwd> -e %s", sh.Path)
	case domain.CLITermHostITerm2:
		return fmt.Sprintf("iTerm2 → cd <cwd> && %s", sh.Label)
	case domain.CLITermHostAppleTerm:
		return fmt.Sprintf("Terminal.app → cd <cwd> && %s", sh.Label)
	case domain.CLITermHostPowerShell:
		return fmt.Sprintf("start <title> /D <cwd> %s", sh.Path)
	case domain.CLITermHostCustom:
		exe := cfg.CustomHostPath
		if exe == "" {
			exe = "<custom-terminal>"
		}
		if cfg.CustomHostArgs != "" {
			return fmt.Sprintf("%s %s", exe, cfg.CustomHostArgs)
		}
		return fmt.Sprintf("%s %s", exe, sh.Path)
	default:
		cmdSummary := strings.Join(buildAgentCommandWithShell("claude", "", "", sh), " ")
		if len(cmdSummary) > 120 {
			cmdSummary = cmdSummary[:117] + "..."
		}
		return cmdSummary
	}
}

func inferShellDialect(path string) string {
	low := strings.ToLower(filepath.Base(strings.TrimSpace(path)))
	switch {
	case strings.Contains(low, "pwsh") || strings.Contains(low, "powershell"):
		return "pwsh"
	case low == "cmd" || low == "cmd.exe":
		return "cmd"
	case low == "wsl" || low == "wsl.exe":
		return "wsl"
	case low == "nu" || low == "nu.exe":
		return "nu"
	default:
		return "posix"
	}
}

func findNushell() string {
	if runtime.GOOS == "windows" {
		if p := findExecutable("nu.exe"); p != "" {
			return p
		}
		if local := os.Getenv("LOCALAPPDATA"); local != "" {
			cand := filepath.Join(local, "Programs", "nu", "bin", "nu.exe")
			if pathExistsFile(cand) {
				return cand
			}
		}
		return ""
	}
	return findExecutable("nu", "/opt/homebrew/bin/nu", "/usr/local/bin/nu", "/usr/bin/nu")
}

func resolveCandidate(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if pathExistsFile(s) {
		return s
	}
	return findExecutable(s)
}

func findExecutable(names ...string) string {
	freshDirs := platform.FreshPathDirs()
	for _, n := range names {
		n = strings.TrimSpace(n)
		if n == "" {
			continue
		}
		if filepath.IsAbs(n) {
			if pathExistsExecutable(n) {
				return n
			}
			continue
		}
		if p, err := exec.LookPath(n); err == nil {
			return p
		}
		for _, dir := range freshDirs {
			cand := filepath.Join(dir, n)
			if pathExistsExecutable(cand) {
				return cand
			}
		}
	}
	return ""
}

func pathExistsFile(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}

func pathExistsExecutable(p string) bool {
	st, err := os.Stat(p)
	if err != nil || st.IsDir() {
		return false
	}
	if runtime.GOOS == "windows" {
		return true
	}
	return st.Mode()&0o111 != 0
}

func macAppRoots() []string {
	roots := []string{"/Applications"}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		roots = append(roots, filepath.Join(home, "Applications"))
	} else if home := os.Getenv("HOME"); home != "" {
		roots = append(roots, filepath.Join(home, "Applications"))
	}
	return roots
}

func findWindowsPowerShell() string {
	if p := findExecutable("powershell.exe"); p != "" {
		return p
	}
	if sysRoot := os.Getenv("SystemRoot"); sysRoot != "" {
		cand := filepath.Join(sysRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
		if pathExistsFile(cand) {
			return cand
		}
	}
	return ""
}

func findWindowsCMD() string {
	if comspec := strings.TrimSpace(os.Getenv("ComSpec")); comspec != "" && pathExistsFile(comspec) {
		return comspec
	}
	return findExecutable("cmd.exe")
}

func findWindowsTerminal() string {
	if p := findExecutable("wt.exe"); p != "" {
		return p
	}
	if local := os.Getenv("LOCALAPPDATA"); local != "" {
		cand := filepath.Join(local, "Microsoft", "WindowsApps", "wt.exe")
		if pathExistsFile(cand) {
			return cand
		}
	}
	return ""
}

func findGitBash() string {
	candidates := []string{
		`C:\Program Files\Git\bin\bash.exe`,
		`C:\Program Files\Git\usr\bin\bash.exe`,
		`C:\Program Files (x86)\Git\bin\bash.exe`,
	}
	if pf := os.Getenv("ProgramFiles"); pf != "" {
		candidates = append([]string{
			filepath.Join(pf, "Git", "bin", "bash.exe"),
			filepath.Join(pf, "Git", "usr", "bin", "bash.exe"),
		}, candidates...)
	}
	if gitPath := findExecutable("git.exe"); gitPath != "" {
		gitRoot := filepath.Dir(filepath.Dir(gitPath))
		candidates = append([]string{
			filepath.Join(gitRoot, "bin", "bash.exe"),
			filepath.Join(gitRoot, "usr", "bin", "bash.exe"),
		}, candidates...)
	}
	for _, c := range candidates {
		if pathExistsFile(c) {
			return c
		}
	}
	return ""
}

func findMacAppOrBin(appName, binName string) string {
	if p := findExecutable(binName); p != "" {
		return p
	}
	for _, root := range macAppRoots() {
		bundle := filepath.Join(root, appName+".app")
		if st, err := os.Stat(bundle); err == nil && st.IsDir() {
			return bundle
		}
	}
	return ""
}

func findMacBundleBinary(appName, binName string) string {
	if p := findExecutable(binName); p != "" {
		return p
	}
	if runtime.GOOS != "darwin" {
		return ""
	}
	for _, root := range macAppRoots() {
		cand := filepath.Join(root, appName+".app", "Contents", "MacOS", binName)
		if pathExistsExecutable(cand) {
			return cand
		}
	}
	return ""
}

func splitSimpleArgs(raw string) []string {
	var out []string
	var cur strings.Builder
	var quote rune
	for _, r := range strings.TrimSpace(raw) {
		switch {
		case quote != 0:
			if r == quote {
				quote = 0
			} else {
				cur.WriteRune(r)
			}
		case r == '"' || r == '\'':
			quote = r
		case r == ' ' || r == '\t':
			if cur.Len() > 0 {
				out = append(out, cur.String())
				cur.Reset()
			}
		default:
			cur.WriteRune(r)
		}
	}
	if cur.Len() > 0 {
		out = append(out, cur.String())
	}
	return out
}
