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

	"kephal/internal/domain"
	"kephal/internal/platform"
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
			Name:      "Built-in terminal",
			NameZH:    "内置终端",
			Desc:      "Native GPU-accelerated multi-tab PTY embedded inside Kephal (zero external setup).",
			DescZH:    "Kephal 原生内嵌 GPU 多标签终端，免外部配置、全平台开箱即用。",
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

// AgentLaunchSpec carries Kephal-managed runtime executable, isolation flags,
// and scoped non-secret environment overrides applied when launching an interactive
// Agent CLI tab so CLI mode stays strictly zero-intrusive across Built-in, Tern,
// and External terminals.
type AgentLaunchSpec struct {
	Executable  string          // Optional binary path or command name (defaults to claude/codex/agy)
	ExtraArgs   []string        // Pre-prompt isolation flags (e.g. --gemini_dir, --setting-sources=, --mcp-config)
	Env         []domain.EnvVar // Non-secret scoped env overrides (e.g. CODEX_HOME, CLAUDE_CONFIG_DIR)
	UnsetEnv    []string        // Parent env vars to clear before starting the agent
	EnvFile     string          // Optional 0600 one-shot env file sourced & removed before starting the agent (keeps secrets out of argv)
	EnvFileKeys []string        // Non-secret key names contained in EnvFile (used by PowerShell finally restore)
	// Wrapper is an optional OS-sandbox argv prefix (e.g. `bwrap ... --`) placed in
	// front of the agent binary so only the agent, not the user's shell, is jailed.
	Wrapper []string
}

// BuildAgentCommand constructs a cross-platform shell command to launch an Agent CLI
// (`claude`, `codex`, `agy`) or interactive shell (`shell`) using the user's selected shell.
func BuildAgentCommand(kind, taskFile, initialPrompt string, cfg domain.CLITerminalConfig) []string {
	return BuildAgentCommandWithSpec(kind, taskFile, initialPrompt, cfg, nil)
}

// BuildAgentCommandWithSpec constructs a cross-platform shell command to launch an Agent CLI
// with optional zero-intrusive isolation flags and scoped environment variables.
func BuildAgentCommandWithSpec(kind, taskFile, initialPrompt string, cfg domain.CLITerminalConfig, spec *AgentLaunchSpec) []string {
	return buildAgentCommandWithShellSpec(kind, taskFile, initialPrompt, ResolveShell(cfg), spec)
}

func buildAgentCommandWithShell(kind, taskFile, initialPrompt string, sh ResolvedShell) []string {
	return buildAgentCommandWithShellSpec(kind, taskFile, initialPrompt, sh, nil)
}

func buildAgentCommandWithShellSpec(kind, taskFile, initialPrompt string, sh ResolvedShell, spec *AgentLaunchSpec) []string {
	kind = strings.ToLower(strings.TrimSpace(kind))
	effPrompt := strings.TrimSpace(initialPrompt)
	if effPrompt == "" && strings.TrimSpace(taskFile) != "" {
		effPrompt = fmt.Sprintf("请先阅读任务契约文件 %s ，确认目标、沙盒边界与验收标准后立即开始执行。", taskFile)
	}
	cleanSpec := sanitizeSpecForDialect(spec, sh.Dialect)

	switch sh.Dialect {
	case "pwsh":
		return buildPowerShellAgentCommandWithSpec(sh, kind, taskFile, effPrompt, cleanSpec)
	case "cmd":
		return buildCMDAgentCommandWithSpec(sh, kind, taskFile, effPrompt, cleanSpec)
	case "wsl":
		inner := buildPosixScriptWithSpec(kind, taskFile, effPrompt, "sh", cleanSpec)
		if kind == "shell" && effPrompt == "" && strings.TrimSpace(taskFile) == "" {
			return []string{sh.Path}
		}
		return []string{sh.Path, "--", "sh", "-lc", inner}
	case "nu":
		return buildNushellAgentCommandWithSpec(sh, kind, taskFile, effPrompt, cleanSpec)
	default:
		return buildPosixAgentCommandWithSpec(sh, kind, taskFile, effPrompt, cleanSpec)
	}
}

// BuildTernLaunchCommand constructs the `-- COMMAND...` tokens passed to `tern new session/tab`
// when Tern's block shell is already configured to `sh.Path` via `TERN_CONFIG_DIR/settings.json`.
// Returning nil omits `--` so Tern spawns a pure native interactive `sh.Path` directly.
func BuildTernLaunchCommand(kind, taskFile, initialPrompt string, sh ResolvedShell) []string {
	return BuildTernLaunchCommandWithSpec(kind, taskFile, initialPrompt, sh, nil)
}

// BuildTernLaunchCommandWithSpec constructs `-- COMMAND...` tokens for Tern with optional
// zero-intrusive Agent CLI isolation flags and scoped environment variables.
func BuildTernLaunchCommandWithSpec(kind, taskFile, initialPrompt string, sh ResolvedShell, spec *AgentLaunchSpec) []string {
	kind = strings.ToLower(strings.TrimSpace(kind))
	effPrompt := strings.TrimSpace(initialPrompt)
	if effPrompt == "" && strings.TrimSpace(taskFile) != "" {
		effPrompt = fmt.Sprintf("请先阅读任务契约文件 %s ，确认目标、沙盒边界与验收标准后立即开始执行。", taskFile)
	}
	if (kind == "" || kind == "shell") && effPrompt == "" && strings.TrimSpace(taskFile) == "" && len(sh.Extra) == 0 {
		return nil
	}
	cleanSpec := sanitizeSpecForDialect(spec, sh.Dialect)

	switch sh.Dialect {
	case "pwsh":
		script := buildPowerShellScriptWithSpec(sh, kind, taskFile, effPrompt, cleanSpec)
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
		expr := buildCMDScriptWithSpec(kind, effPrompt, cleanSpec)
		if expr == "" {
			return nil
		}
		return []string{`cmd /K "` + expr + `"`}
	case "nu":
		return []string{buildNushellScriptWithSpec(kind, taskFile, effPrompt, sh.Path, cleanSpec)}
	case "wsl":
		inner := buildPosixScriptWithSpec(kind, taskFile, effPrompt, "sh", cleanSpec)
		b64 := base64.StdEncoding.EncodeToString([]byte(inner))
		// Tern splits WSL command tokens on spaces before `--shell-type login --`; keep the
		// script argument completely space-free using ${IFS} so sh -lc decodes it losslessly.
		return []string{"sh", "-lc", fmt.Sprintf(`eval${IFS}"$(printf${IFS}%%s${IFS}%s|base64${IFS}-d)"`, b64)}
	default:
		if strings.Contains(strings.ToLower(filepath.Base(sh.Path)), "fish") {
			return []string{buildFishScriptWithSpec(kind, taskFile, effPrompt, sh.Path, cleanSpec)}
		}
		return []string{buildPosixScriptWithSpec(kind, taskFile, effPrompt, sh.Path, cleanSpec)}
	}
}

func isValidEnvKey(k string) bool {
	if k == "" {
		return false
	}
	for i := 0; i < len(k); i++ {
		c := k[i]
		isAlpha := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
		isDigit := c >= '0' && c <= '9'
		if i == 0 && !isAlpha {
			return false
		}
		if !isAlpha && !isDigit {
			return false
		}
	}
	return true
}

func isSimpleCommandToken(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' {
			continue
		}
		return false
	}
	return true
}

func looksLikeWindowsHostPath(s string) bool {
	if strings.Contains(s, `\`) {
		return true
	}
	return len(s) >= 2 && ((s[0] >= 'a' && s[0] <= 'z') || (s[0] >= 'A' && s[0] <= 'Z')) && s[1] == ':'
}

func sanitizeSpecForDialect(spec *AgentLaunchSpec, dialect string) *AgentLaunchSpec {
	if spec == nil {
		return nil
	}
	out := &AgentLaunchSpec{}
	exe := strings.TrimSpace(spec.Executable)
	if dialect == "wsl" && looksLikeWindowsHostPath(exe) {
		exe = ""
	}
	out.Executable = exe
	if dialect != "wsl" && len(spec.Wrapper) > 0 {
		out.Wrapper = append([]string(nil), spec.Wrapper...)
	}

	skipArgs := dialect == "wsl" && runtime.GOOS == "windows"
	if !skipArgs {
		for _, a := range spec.ExtraArgs {
			if dialect == "wsl" && looksLikeWindowsHostPath(a) {
				skipArgs = true
				break
			}
		}
	}
	if !skipArgs && len(spec.ExtraArgs) > 0 {
		out.ExtraArgs = append([]string(nil), spec.ExtraArgs...)
	}

	seenEnv := make(map[string]int, len(spec.Env))
	for _, kv := range spec.Env {
		k := strings.TrimSpace(kv.Key)
		if !isValidEnvKey(k) {
			continue
		}
		if dialect == "wsl" && looksLikeWindowsHostPath(kv.Value) {
			continue
		}
		normKey := k
		if dialect == "pwsh" || dialect == "cmd" {
			normKey = strings.ToUpper(k)
		}
		if idx, exists := seenEnv[normKey]; exists {
			out.Env[idx] = domain.EnvVar{Key: k, Value: kv.Value}
		} else {
			seenEnv[normKey] = len(out.Env)
			out.Env = append(out.Env, domain.EnvVar{Key: k, Value: kv.Value})
		}
	}

	seenUnset := make(map[string]struct{}, len(spec.UnsetEnv))
	for _, raw := range spec.UnsetEnv {
		k := strings.TrimSpace(raw)
		if !isValidEnvKey(k) {
			continue
		}
		normKey := k
		if dialect == "pwsh" || dialect == "cmd" {
			normKey = strings.ToUpper(k)
		}
		if _, setExplicitly := seenEnv[normKey]; setExplicitly {
			continue
		}
		if _, dup := seenUnset[normKey]; dup {
			continue
		}
		seenUnset[normKey] = struct{}{}
		out.UnsetEnv = append(out.UnsetEnv, k)
	}

	envFile := strings.TrimSpace(spec.EnvFile)
	if dialect == "wsl" && looksLikeWindowsHostPath(envFile) {
		envFile = ""
	}
	out.EnvFile = envFile
	if envFile != "" && len(spec.EnvFileKeys) > 0 {
		for _, raw := range spec.EnvFileKeys {
			k := strings.TrimSpace(raw)
			if isValidEnvKey(k) {
				out.EnvFileKeys = append(out.EnvFileKeys, k)
			}
		}
	}

	if out.Executable == "" && len(out.ExtraArgs) == 0 && len(out.Env) == 0 && len(out.UnsetEnv) == 0 && out.EnvFile == "" && len(out.Wrapper) == 0 {
		return nil
	}
	return out
}

func resolveAgentInvocation(kind, effPrompt string, spec *AgentLaunchSpec) (bin, displayName string, args []string, ok bool) {
	switch kind {
	case "claude", "codex", "agy", "pi", "dim":
		displayName = kind
	default:
		return "", "", nil, false
	}
	bin = displayName
	if kind == "dim" {
		bin = "dimcode"
	}
	if spec != nil && strings.TrimSpace(spec.Executable) != "" {
		bin = strings.TrimSpace(spec.Executable)
	}
	if spec != nil && len(spec.ExtraArgs) > 0 {
		args = append(args, spec.ExtraArgs...)
	}
	if effPrompt != "" {
		if kind == "agy" {
			args = append(args, "-i", effPrompt)
		} else {
			args = append(args, effPrompt)
		}
	}
	if spec != nil && len(spec.Wrapper) > 0 {
		wrapped := append(append([]string(nil), spec.Wrapper[1:]...), bin)
		return spec.Wrapper[0], displayName, append(wrapped, args...), true
	}
	return bin, displayName, args, true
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

func psToken(s string) string {
	if isSimpleCommandToken(s) {
		return s
	}
	return psSingleQuote(s)
}

func psArg(s string) string {
	if s == "-i" || (strings.HasPrefix(s, "--") && isSimpleCommandToken(s)) {
		return s
	}
	return psSingleQuote(s)
}

func buildPowerShellScript(sh ResolvedShell, kind, taskFile, effPrompt string) string {
	return buildPowerShellScriptWithSpec(sh, kind, taskFile, effPrompt, nil)
}

func buildPowerShellScriptWithSpec(sh ResolvedShell, kind, taskFile, effPrompt string, spec *AgentLaunchSpec) string {
	if kind == "" || kind == "shell" {
		if effPrompt == "" && strings.TrimSpace(taskFile) == "" {
			return ""
		}
		return fmt.Sprintf("Write-Host '[Kephal · Shell]' -ForegroundColor Cyan; %s", effPrompt)
	}

	bin, displayName, args, ok := resolveAgentInvocation(kind, effPrompt, spec)
	if !ok {
		return ""
	}
	var inv strings.Builder
	fmt.Fprintf(&inv, "& %s", psToken(bin))
	for _, a := range args {
		fmt.Fprintf(&inv, " %s", psArg(a))
	}
	invokeExpr := inv.String()

	if spec != nil && (len(spec.Env) > 0 || len(spec.UnsetEnv) > 0 || spec.EnvFile != "") {
		var keys []string
		for _, k := range spec.UnsetEnv {
			keys = append(keys, psSingleQuote(k))
		}
		for _, k := range spec.EnvFileKeys {
			keys = append(keys, psSingleQuote(k))
		}
		for _, kv := range spec.Env {
			keys = append(keys, psSingleQuote(kv.Key))
		}
		var body strings.Builder
		if len(spec.UnsetEnv) > 0 {
			var rm []string
			for _, k := range spec.UnsetEnv {
				rm = append(rm, "Env:"+k)
			}
			fmt.Fprintf(&body, "Remove-Item %s -ErrorAction SilentlyContinue; ", strings.Join(rm, ","))
		}
		if spec.EnvFile != "" {
			qFile := psSingleQuote(spec.EnvFile)
			fmt.Fprintf(&body, "if (Test-Path -LiteralPath %s) { try { . %s } finally { Remove-Item -LiteralPath %s -Force -ErrorAction SilentlyContinue } }; ", qFile, qFile, qFile)
		}
		for _, kv := range spec.Env {
			fmt.Fprintf(&body, "$env:%s = %s; ", kv.Key, psSingleQuote(kv.Value))
		}
		body.WriteString(invokeExpr)
		invokeExpr = fmt.Sprintf("$__vx=@{}; foreach($__k in @(%s)){$__vx[$__k]=[Environment]::GetEnvironmentVariable($__k,'Process')}; try { %s } finally { foreach($__k in $__vx.Keys){[Environment]::SetEnvironmentVariable($__k,$__vx[$__k],'Process')} }",
			strings.Join(keys, ","), body.String())
	}

	var sb strings.Builder
	fmt.Fprintf(&sb, "Write-Host '[Kephal · %s CLI]  (%s)' -ForegroundColor Cyan; ", strings.ToUpper(kind), sh.Label)
	if taskFile != "" {
		fmt.Fprintf(&sb, "if (Test-Path %s) { Write-Host ('Contract: ' + %s) -ForegroundColor Yellow }; ", psSingleQuote(taskFile), psSingleQuote(taskFile))
	}
	elseCleanup := ""
	if spec != nil && spec.EnvFile != "" {
		elseCleanup = fmt.Sprintf("Remove-Item -LiteralPath %s -Force -ErrorAction SilentlyContinue; ", psSingleQuote(spec.EnvFile))
	}
	fmt.Fprintf(&sb, "if (Get-Command %s -ErrorAction SilentlyContinue) { %s } else { %sWrite-Host '%s 未在 PATH 中找到，已降级进入本地 Shell。' -ForegroundColor Yellow }", psToken(bin), invokeExpr, elseCleanup, displayName)
	return sb.String()
}

func buildPowerShellAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	return buildPowerShellAgentCommandWithSpec(sh, kind, taskFile, effPrompt, nil)
}

func buildPowerShellAgentCommandWithSpec(sh ResolvedShell, kind, taskFile, effPrompt string, spec *AgentLaunchSpec) []string {
	script := buildPowerShellScriptWithSpec(sh, kind, taskFile, effPrompt, spec)
	if script == "" {
		return append([]string{sh.Path, "-NoLogo"}, sh.Extra...)
	}
	args := append([]string{sh.Path, "-NoLogo", "-NoExit"}, sh.Extra...)
	return append(args, "-Command", script)
}

func cmdDoubleQuote(s string) string {
	return `"` + strings.ReplaceAll(s, `"`, `\"`) + `"`
}

func cmdArg(s string) string {
	if s == "-i" || (strings.HasPrefix(s, "--") && isSimpleCommandToken(s)) {
		return s
	}
	return cmdDoubleQuote(s)
}

func buildCMDScript(kind, effPrompt string) string {
	return buildCMDScriptWithSpec(kind, effPrompt, nil)
}

func buildCMDScriptWithSpec(kind, effPrompt string, spec *AgentLaunchSpec) string {
	if kind == "" || kind == "shell" {
		return effPrompt
	}
	bin, displayName, args, ok := resolveAgentInvocation(kind, effPrompt, spec)
	if !ok {
		return ""
	}
	binToken := bin
	if !isSimpleCommandToken(bin) {
		binToken = cmdDoubleQuote(bin)
	}
	var inv strings.Builder
	inv.WriteString(binToken)
	for _, a := range args {
		inv.WriteByte(' ')
		inv.WriteString(cmdArg(a))
	}
	invokeExpr := inv.String()
	if spec != nil && (len(spec.Env) > 0 || len(spec.UnsetEnv) > 0 || spec.EnvFile != "") {
		var parts []string
		parts = append(parts, "setlocal")
		for _, k := range spec.UnsetEnv {
			parts = append(parts, fmt.Sprintf(`set "%s="`, k))
		}
		if spec.EnvFile != "" {
			qf := cmdDoubleQuote(spec.EnvFile)
			parts = append(parts, fmt.Sprintf(`(if exist %s (call %s & del /f /q %s >nul 2>nul))`, qf, qf, qf))
		}
		for _, kv := range spec.Env {
			cleanVal := strings.ReplaceAll(kv.Value, `"`, "")
			parts = append(parts, fmt.Sprintf(`set "%s=%s"`, kv.Key, cleanVal))
		}
		parts = append(parts, invokeExpr, "endlocal")
		invokeExpr = "(" + strings.Join(parts, " & ") + ")"
	}
	elseCleanup := ""
	if spec != nil && spec.EnvFile != "" {
		elseCleanup = fmt.Sprintf("del /f /q %s >nul 2>nul & ", cmdDoubleQuote(spec.EnvFile))
	}
	if strings.ContainsAny(bin, `/\`) {
		return fmt.Sprintf("echo [Kephal - %s CLI] && (if exist %s (%s) else (%secho %s not found in PATH))", strings.ToUpper(kind), cmdDoubleQuote(bin), invokeExpr, elseCleanup, displayName)
	}
	return fmt.Sprintf("echo [Kephal - %s CLI] && (where %s >nul 2>nul && %s || (%secho %s not found in PATH))", strings.ToUpper(kind), binToken, invokeExpr, elseCleanup, displayName)
}

func buildCMDAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	return buildCMDAgentCommandWithSpec(sh, kind, taskFile, effPrompt, nil)
}

func buildCMDAgentCommandWithSpec(sh ResolvedShell, kind, taskFile, effPrompt string, spec *AgentLaunchSpec) []string {
	expr := buildCMDScriptWithSpec(kind, effPrompt, spec)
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

func nuArg(s string) string {
	if s == "-i" || (strings.HasPrefix(s, "--") && isSimpleCommandToken(s)) {
		return s
	}
	return nuQuote(s)
}

func buildNushellScript(kind, taskFile, effPrompt, shellPath string) string {
	return buildNushellScriptWithSpec(kind, taskFile, effPrompt, shellPath, nil)
}

func buildNushellScriptWithSpec(kind, taskFile, effPrompt, shellPath string, spec *AgentLaunchSpec) string {
	if kind == "" || kind == "shell" {
		var sb strings.Builder
		sb.WriteString("print '[Kephal · Shell]'; ")
		if effPrompt != "" {
			fmt.Fprintf(&sb, "%s; ", effPrompt)
		}
		fmt.Fprintf(&sb, "^%s -l", nuQuote(shellPath))
		return sb.String()
	}

	bin, displayName, args, ok := resolveAgentInvocation(kind, effPrompt, spec)
	if !ok {
		return fmt.Sprintf("^%s -l", nuQuote(shellPath))
	}
	nuBin := bin
	if !isSimpleCommandToken(bin) {
		nuBin = nuQuote(bin)
	}
	var inv strings.Builder
	fmt.Fprintf(&inv, "^%s", nuBin)
	for _, a := range args {
		fmt.Fprintf(&inv, " %s", nuArg(a))
	}
	invokeExpr := inv.String()
	if spec != nil && (len(spec.Env) > 0 || len(spec.UnsetEnv) > 0 || spec.EnvFile != "") {
		inner := invokeExpr
		if len(spec.Env) > 0 {
			pairs := make([]string, 0, len(spec.Env))
			for _, kv := range spec.Env {
				pairs = append(pairs, fmt.Sprintf("%s: %s", kv.Key, nuQuote(kv.Value)))
			}
			inner = fmt.Sprintf("with-env { %s } { %s }", strings.Join(pairs, ", "), inner)
		}
		if spec.EnvFile != "" {
			qf := nuQuote(spec.EnvFile)
			inner = fmt.Sprintf("if (%s | path exists) { let __vx_env = (open %s | from json); rm -f %s; with-env $__vx_env { %s } } else { %s }", qf, qf, qf, inner, inner)
		}
		if len(spec.UnsetEnv) > 0 {
			inner = fmt.Sprintf("do { hide-env -i %s; %s }", strings.Join(spec.UnsetEnv, " "), inner)
		}
		invokeExpr = inner
	}

	var sb strings.Builder
	fmt.Fprintf(&sb, "print %s; ", nuQuote(fmt.Sprintf("[Kephal · %s CLI]  (Nushell)", strings.ToUpper(kind))))
	if taskFile != "" {
		fmt.Fprintf(&sb, "if (%s | path exists) { print %s }; ", nuQuote(taskFile), nuQuote("Contract: "+taskFile))
	}
	checkExpr := fmt.Sprintf("which %s | is-not-empty", bin)
	if strings.ContainsAny(bin, `/\`) {
		checkExpr = fmt.Sprintf("%s | path exists", nuQuote(bin))
	}
	elseCleanup := ""
	if spec != nil && spec.EnvFile != "" {
		qf := nuQuote(spec.EnvFile)
		elseCleanup = fmt.Sprintf("if (%s | path exists) { rm -f %s }; ", qf, qf)
	}
	fmt.Fprintf(&sb, "if (%s) { %s } else { %sprint %s }; ^%s -l",
		checkExpr, invokeExpr, elseCleanup, nuQuote(displayName+" 未在 PATH 中找到，已降级进入本地 Shell。"), nuQuote(shellPath))
	return sb.String()
}

func buildNushellAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	return buildNushellAgentCommandWithSpec(sh, kind, taskFile, effPrompt, nil)
}

func buildNushellAgentCommandWithSpec(sh ResolvedShell, kind, taskFile, effPrompt string, spec *AgentLaunchSpec) []string {
	if (kind == "" || kind == "shell") && effPrompt == "" && strings.TrimSpace(taskFile) == "" {
		if len(sh.Extra) > 0 {
			return append([]string{sh.Path}, sh.Extra...)
		}
		return []string{sh.Path, "-l"}
	}
	args := append([]string{sh.Path}, sh.Extra...)
	return append(args, "-l", "-c", buildNushellScriptWithSpec(kind, taskFile, effPrompt, sh.Path, spec))
}

func fishQuote(s string) string {
	r := strings.NewReplacer(`\`, `\\`, `'`, `\'`)
	return "'" + r.Replace(s) + "'"
}

func fishToken(s string) string {
	if isSimpleCommandToken(s) {
		return s
	}
	return fishQuote(s)
}

func fishArg(s string) string {
	if s == "-i" || (strings.HasPrefix(s, "--") && isSimpleCommandToken(s)) {
		return s
	}
	return fishQuote(s)
}

func buildFishScript(kind, taskFile, effPrompt, shellPath string) string {
	return buildFishScriptWithSpec(kind, taskFile, effPrompt, shellPath, nil)
}

func buildFishScriptWithSpec(kind, taskFile, effPrompt, shellPath string, spec *AgentLaunchSpec) string {
	if kind == "" || kind == "shell" {
		if effPrompt != "" {
			return fmt.Sprintf("%s; exec %s -l", effPrompt, fishQuote(shellPath))
		}
		return "exec " + fishQuote(shellPath) + " -l"
	}
	bin, displayName, args, ok := resolveAgentInvocation(kind, effPrompt, spec)
	if !ok {
		return "exec " + fishQuote(shellPath) + " -l"
	}
	var execParts []string
	if spec != nil && len(spec.UnsetEnv) > 0 {
		execParts = append(execParts, "set -e "+strings.Join(spec.UnsetEnv, " "))
	}
	if spec != nil && spec.EnvFile != "" {
		qf := fishQuote(spec.EnvFile)
		execParts = append(execParts, fmt.Sprintf("if test -f %s; source %s; rm -f %s; end", qf, qf, qf))
	}
	var cmd strings.Builder
	cmd.WriteString("exec ")
	if spec != nil && len(spec.Env) > 0 {
		cmd.WriteString("env ")
		for _, kv := range spec.Env {
			fmt.Fprintf(&cmd, "%s=%s ", kv.Key, fishQuote(kv.Value))
		}
	}
	cmd.WriteString(fishToken(bin))
	for _, a := range args {
		cmd.WriteByte(' ')
		cmd.WriteString(fishArg(a))
	}
	execParts = append(execParts, cmd.String())
	checkExpr := "type -q " + fishToken(bin)
	if strings.ContainsAny(bin, `/\`) {
		checkExpr = "test -x " + fishQuote(bin)
	}
	elseCleanup := ""
	if spec != nil && spec.EnvFile != "" {
		elseCleanup = fmt.Sprintf("rm -f %s; ", fishQuote(spec.EnvFile))
	}
	return fmt.Sprintf("if %s; %s; else; %secho %s; exec %s -l; end",
		checkExpr, strings.Join(execParts, "; "), elseCleanup, fishQuote(displayName+" 未在 PATH 中找到，已降级进入本地 Shell。"), fishQuote(shellPath))
}

func posixToken(s string) string {
	if isSimpleCommandToken(s) {
		return s
	}
	return shellQuote(s)
}

func posixArg(s string) string {
	if s == "-i" || (strings.HasPrefix(s, "--") && isSimpleCommandToken(s)) {
		return s
	}
	return shellQuote(s)
}

func buildPosixAgentCommand(sh ResolvedShell, kind, taskFile, effPrompt string) []string {
	return buildPosixAgentCommandWithSpec(sh, kind, taskFile, effPrompt, nil)
}

func buildPosixAgentCommandWithSpec(sh ResolvedShell, kind, taskFile, effPrompt string, spec *AgentLaunchSpec) []string {
	if (kind == "" || kind == "shell") && effPrompt == "" && strings.TrimSpace(taskFile) == "" {
		if len(sh.Extra) > 0 {
			return append([]string{sh.Path}, sh.Extra...)
		}
		return []string{sh.Path, "-l"}
	}
	args := append([]string{sh.Path}, sh.Extra...)
	if strings.Contains(strings.ToLower(filepath.Base(sh.Path)), "fish") {
		return append(args, "-l", "-c", buildFishScriptWithSpec(kind, taskFile, effPrompt, sh.Path, spec))
	}
	return append(args, "-lc", buildPosixScriptWithSpec(kind, taskFile, effPrompt, sh.Path, spec))
}

func buildPosixScript(kind, taskFile, effPrompt, shellPath string) string {
	return buildPosixScriptWithSpec(kind, taskFile, effPrompt, shellPath, nil)
}

func buildPosixScriptWithSpec(kind, taskFile, effPrompt, shellPath string, spec *AgentLaunchSpec) string {
	if kind == "" || kind == "shell" {
		var sb strings.Builder
		fmt.Fprintf(&sb, "printf '\\033[1;36m[Kephal · Shell]\\033[0m\\n'; ")
		if effPrompt != "" {
			fmt.Fprintf(&sb, "%s; ", effPrompt)
		}
		fmt.Fprintf(&sb, "exec %s -l", shellQuote(shellPath))
		return sb.String()
	}

	bin, displayName, args, ok := resolveAgentInvocation(kind, effPrompt, spec)
	if !ok {
		return "exec " + shellQuote(shellPath) + " -l"
	}

	var execPrefix strings.Builder
	if spec != nil && len(spec.UnsetEnv) > 0 {
		execPrefix.WriteString("unset " + strings.Join(spec.UnsetEnv, " ") + "; ")
	}
	if spec != nil && spec.EnvFile != "" {
		qf := shellQuote(spec.EnvFile)
		fmt.Fprintf(&execPrefix, "if [ -f %s ]; then . %s; rm -f %s; fi; ", qf, qf, qf)
	}
	var cmd strings.Builder
	cmd.WriteString(execPrefix.String())
	cmd.WriteString("exec ")
	if spec != nil && len(spec.Env) > 0 {
		cmd.WriteString("env ")
		for _, kv := range spec.Env {
			fmt.Fprintf(&cmd, "%s=%s ", kv.Key, shellQuote(kv.Value))
		}
	}
	cmd.WriteString(posixToken(bin))
	for _, a := range args {
		cmd.WriteByte(' ')
		cmd.WriteString(posixArg(a))
	}
	execExpr := cmd.String()

	checkExpr := fmt.Sprintf("command -v %s >/dev/null 2>&1", posixToken(bin))
	if strings.ContainsAny(bin, `/\`) {
		checkExpr = fmt.Sprintf("[ -x %s ]", shellQuote(bin))
	}

	var script strings.Builder
	fmt.Fprintf(&script, "printf '\\033[1;36m[Kephal · %s CLI]\\033[0m  cwd: %s\\n'; ", strings.ToUpper(kind), cwdHint(taskFile))
	if taskFile != "" {
		fmt.Fprintf(&script, "if [ -f %s ]; then printf '\\033[0;33mContract: %s\\033[0m\\n'; fi; ", shellQuote(taskFile), taskFile)
	}
	elseCleanup := ""
	if spec != nil && spec.EnvFile != "" {
		elseCleanup = fmt.Sprintf("rm -f %s; ", shellQuote(spec.EnvFile))
	}
	fmt.Fprintf(&script, "if %s; then %s; else %sprintf '\\033[1;33m%s 未在 PATH 中找到，已降级进入本地 Shell。\\033[0m\\n'; exec %s -l; fi", checkExpr, execExpr, elseCleanup, displayName, shellQuote(shellPath))
	return script.String()
}

// ResolveTernBinary locates the host Tern CLI binary checking custom override, env var,
// PATH, and known per-OS install locations (including Windows `%LOCALAPPDATA%\Programs\Tern`).
func ResolveTernBinary(customPath string) string {
	if p := resolveCandidate(customPath); p != "" {
		return p
	}
	if env := strings.TrimSpace(os.Getenv("KEPHAL_TERN")); env != "" {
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
		return fmt.Sprintf("[Built-in terminal] %s (%s)", sh.Label, sh.Path)
	case domain.CLITermHostTern:
		bin := ResolveTernBinary(cfg.TernPath)
		if bin == "" {
			bin = "tern"
		}
		return fmt.Sprintf("TERN_CONFIG_DIR(shell=%s) %s new tab kephal-agents --cwd <cwd>", sh.Path, filepath.Base(bin))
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
