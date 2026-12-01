package extensions

import (
	"context"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	maxCompatScanFiles = 64
	maxCompatFileBytes = 256 << 10
	compatCacheTTL     = 5 * time.Minute
)

var (
	// Overridable in unit tests.
	piRegistryBaseURL = "https://registry.npmjs.org"
	piGitHubRawBase   = "https://raw.githubusercontent.com"
	piMarketHTTP      = &http.Client{Timeout: 10 * time.Second}
	piHostOSOverride  = ""
	piHostCPUOverride = ""

	packumentCacheMu sync.Mutex
	packumentCache   = map[string]cachedPackument{}
)

type cachedPackument struct {
	doc       npmPackumentLatest
	fetchedAt time.Time
}

type npmPackumentLatest struct {
	Name                 string            `json:"name"`
	Version              string            `json:"version"`
	Description          string            `json:"description"`
	License              json.RawMessage   `json:"license"`
	Keywords             []string          `json:"keywords"`
	Author               json.RawMessage   `json:"author"`
	Homepage             string            `json:"homepage"`
	Repository           json.RawMessage   `json:"repository"`
	OS                   []string          `json:"os"`
	CPU                  []string          `json:"cpu"`
	Engines              map[string]string `json:"engines"`
	Scripts              map[string]string `json:"scripts"`
	Dependencies         map[string]string `json:"dependencies"`
	PeerDependencies     map[string]string `json:"peerDependencies"`
	OptionalDependencies map[string]string `json:"optionalDependencies"`
	Pi                   *struct {
		Extensions []string `json:"extensions"`
		Skills     []string `json:"skills"`
		Prompts    []string `json:"prompts"`
		Themes     []string `json:"themes"`
	} `json:"pi"`
	Dist *struct {
		UnpackedSize int64 `json:"unpackedSize"`
	} `json:"dist"`
}

func currentNPMOS() string {
	if piHostOSOverride != "" {
		return piHostOSOverride
	}
	switch runtime.GOOS {
	case "windows":
		return "win32"
	default:
		return runtime.GOOS
	}
}

func currentNPMCPU() string {
	if piHostCPUOverride != "" {
		return piHostCPUOverride
	}
	switch runtime.GOARCH {
	case "amd64":
		return "x64"
	case "386":
		return "ia32"
	default:
		return runtime.GOARCH
	}
}

// matchesNPMPlatformList evaluates npm `os` / `cpu` constraint lists (supporting `!win32` negations).
func matchesNPMPlatformList(allowed []string, current string) bool {
	if len(allowed) == 0 {
		return true
	}
	var positives []string
	for _, raw := range allowed {
		tok := strings.ToLower(strings.TrimSpace(raw))
		if tok == "" {
			continue
		}
		if strings.HasPrefix(tok, "!") {
			if strings.TrimPrefix(tok, "!") == current {
				return false
			}
			continue
		}
		positives = append(positives, tok)
	}
	if len(positives) == 0 {
		return true
	}
	for _, p := range positives {
		if p == current {
			return true
		}
	}
	return false
}

func parseNPMLicense(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return strings.TrimSpace(s)
	}
	var obj struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(raw, &obj) == nil {
		return strings.TrimSpace(obj.Type)
	}
	return ""
}

func parseNPMAuthor(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return strings.TrimSpace(s)
	}
	var obj struct {
		Name string `json:"name"`
	}
	if json.Unmarshal(raw, &obj) == nil {
		return strings.TrimSpace(obj.Name)
	}
	return ""
}

func parseNPMRepoURL(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var u string
	if json.Unmarshal(raw, &u) != nil {
		var obj struct {
			URL string `json:"url"`
		}
		if json.Unmarshal(raw, &obj) == nil {
			u = obj.URL
		}
	}
	return cleanExternalRepoURL(u)
}

func cleanExternalRepoURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	s = strings.TrimPrefix(s, "git+")
	if strings.HasPrefix(s, "git@github.com:") {
		s = "https://github.com/" + strings.TrimPrefix(s, "git@github.com:")
	} else if strings.HasPrefix(s, "git://") {
		s = "https://" + strings.TrimPrefix(s, "git://")
	} else if strings.HasPrefix(s, "ssh://git@github.com/") {
		s = "https://github.com/" + strings.TrimPrefix(s, "ssh://git@github.com/")
	}
	s = strings.TrimSuffix(s, ".git")
	if strings.HasPrefix(s, "http://") || strings.HasPrefix(s, "https://") {
		return s
	}
	if strings.HasPrefix(strings.ToLower(s), "github:") {
		return "https://github.com/" + strings.TrimPrefix(s[len("github:"):], "/")
	}
	return ""
}

var (
	reAnthropicProviderPkg = regexp.MustCompile(`(?i)(^|[-_/])(claude[-_]?bridge|anthropic[-_]?provider|claude[-_]?provider|claude[-_]?auth|claude[-_]?oauth|anthropic[-_]?oauth|anthropic[-_]?auth|claude[-_]?code[-_]?provider|pi[-_]?claude[-_]?code)($|[-_/])`)
	reAnthropicProviderTxt = regexp.MustCompile(`(?i)(uses?\s+claude\s+code\b.*\bprovider|claude\s+agent\s+sdk.*provider|anthropic\s+(model\s+)?provider|anthropic\s+oauth\s+(bridge|login|provider)|claude\s+pro/max\s+oauth)`)
	reMCPOverlapPkg        = regexp.MustCompile(`(?i)(^|[-_/])(pi[-_]?mcp[-_]?(adapter|extension|bridge|client)|mcp[-_]?adapter)($|[-_/])`)
	rePureThemePkg         = regexp.MustCompile(`(?i)(^|[-_/])(pi[-_]?theme|theme[-_]?pack|colorscheme|statusline|footer[-_]?bar|keybindings?)($|[-_/])`)
	reTUIOverlayHint       = regexp.MustCompile(`(?i)\b(tui\s+(overlay|widget|chrome|status\s*bar|footer|dashboard)|statusline|webview\s+windows?|micro-ui|keybindings?)\b`)
	reNativeAddonDep       = regexp.MustCompile(`(?i)^(node-gyp|better-sqlite3|sqlite3|node-pty|sharp|canvas|ffi-napi|ref-napi|tree-sitter|robotjs|@napi-rs/)`)
	reTUIDep               = regexp.MustCompile(`(?i)^(@mariozechner/pi-tui|blessed|neo-blessed|ink|terminal-kit|ncurses)$`)
	reRegisterProviderAnth = regexp.MustCompile(`(?i)registerProvider\s*\(\s*["'\x60][^"'\x60]*(anthropic|claude)[^"'\x60]*["'\x60]`)
	rePiRegisterTool       = regexp.MustCompile(`\bregisterTool\s*\(`)
	rePiRegisterCommand    = regexp.MustCompile(`\bregisterCommand\s*\(`)
	rePiLifecycleHook      = regexp.MustCompile(`\bpi\.on\s*\(`)
	rePiUIDialog           = regexp.MustCompile(`\bui\.(confirm|select|input|editor)\s*\(`)
	rePiUINotify           = regexp.MustCompile(`\bui\.notify\s*\(`)
	rePiUICustom           = regexp.MustCompile(`\bui\.custom\s*\(`)
	rePiUIChrome           = regexp.MustCompile(`\bui\.(setWidget|setStatus|setFooter|setHeader|setEditorComponent|setTheme|setWorkingMessage)\s*\(`)
	rePiRegisterShortcut   = regexp.MustCompile(`\bregisterShortcut\s*\(`)
	reRawTTY               = regexp.MustCompile(`\bsetRawMode\s*\(`)
)

func hasAnyDep(maps ...map[string]string) func(pred func(string) bool) []string {
	return func(pred func(string) bool) []string {
		var matched []string
		seen := map[string]bool{}
		for _, m := range maps {
			for k := range m {
				if !seen[k] && pred(k) {
					seen[k] = true
					matched = append(matched, k)
				}
			}
		}
		sort.Strings(matched)
		return matched
	}
}

func isAnthropicOnlyPackage(name, desc string, keywords []string, deps, peerDeps map[string]string) bool {
	if reAnthropicProviderPkg.MatchString(name) {
		return true
	}
	if reAnthropicProviderTxt.MatchString(desc) {
		return true
	}
	if _, ok := deps["@anthropic-ai/claude-agent-sdk"]; ok {
		return true
	}
	if _, ok := peerDeps["@anthropic-ai/claude-agent-sdk"]; ok {
		return true
	}
	// Keyword combo: explicitly tags claude-agent-sdk without multi-agent markers like codex/openai.
	hasClaudeSDK := false
	hasMultiAgent := false
	for _, kw := range keywords {
		low := strings.ToLower(strings.TrimSpace(kw))
		if low == "claude-agent-sdk" || low == "anthropic-oauth" {
			hasClaudeSDK = true
		}
		if low == "codex" || low == "openai" || low == "cursor" || low == "opencode" {
			hasMultiAgent = true
		}
	}
	return hasClaudeSDK && !hasMultiAgent
}

func addCompatIssue(issues *[]domain.PiCompatIssue, seen map[string]bool, issue domain.PiCompatIssue) {
	if seen[issue.Code] {
		return
	}
	seen[issue.Code] = true
	*issues = append(*issues, issue)
}

func finalizeCompatReport(issues []domain.PiCompatIssue, caps []string, requiredOS []string, requiredNode string, hasPostinstall, inspected, hardBlocked bool) domain.PiCompatReport {
	hasError := false
	hasWarn := false
	for _, is := range issues {
		switch is.Severity {
		case "error":
			hasError = true
		case "warning":
			hasWarn = true
		}
	}
	rep := domain.PiCompatReport{
		HardBlocked:    hardBlocked,
		Inspected:      inspected,
		Capabilities:   caps,
		RequiredOS:     requiredOS,
		RequiredNode:   requiredNode,
		HasPostinstall: hasPostinstall,
		Issues:         issues,
	}
	switch {
	case hasError || hardBlocked:
		rep.Level = domain.PiCompatIncompatible
		if hardBlocked {
			rep.Summary = "Incompatible with Kephal (blocked by platform or policy)"
			rep.SummaryZH = "与 Kephal 不兼容（平台或策略限制）"
		} else {
			rep.Summary = "Incompatible with Kephal headless RPC mode"
			rep.SummaryZH = "与 Kephal 桌面端无头 RPC 模式不兼容"
		}
	case hasWarn:
		rep.Level = domain.PiCompatPartial
		rep.Summary = "Partially compatible — core features work with caveats"
		rep.SummaryZH = "部分兼容 · 核心能力可用，存在注意事项"
	default:
		rep.Level = domain.PiCompatCompatible
		if inspected {
			rep.Summary = "Compatible with Kephal isolated Pi RPC runtime"
			rep.SummaryZH = "兼容 Kephal 0 侵入隔离运行环境"
		} else {
			rep.Summary = "Likely compatible — inspect manifest before installing"
			rep.SummaryZH = "预计兼容 · 安装前将自动拉取清单深度检测"
		}
	}
	return rep
}

// AssessMarketplaceMetadataCompat performs a fast, synchronous compatibility pre-check
// from npm search metadata so every marketplace card displays an immediate compatibility badge.
func AssessMarketplaceMetadataCompat(pkg domain.PiMarketplacePackage) domain.PiCompatReport {
	var (
		issues      []domain.PiCompatIssue
		caps        []string
		seen        = map[string]bool{}
		hardBlocked bool
	)

	name := strings.TrimSpace(pkg.Name)
	desc := strings.TrimSpace(pkg.Description)
	if isAnthropicOnlyPackage(name, desc, pkg.Keywords, nil, nil) {
		hardBlocked = true
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "anthropic_disallowed",
			Severity: "error",
			Title:    "Anthropic / Claude provider unsupported",
			TitleZH:  "不支持 Anthropic / Claude 供应商桥接",
			Detail:   "Kephal disables Anthropic/Claude-SDK model providers for Pi; only OpenAI/Codex and compatible custom providers are permitted.",
			DetailZH: "Kephal 已按策略禁用 Anthropic / Claude SDK 模型供应商桥接，仅支持 OpenAI / Codex 及自定义兼容供应商。",
		})
	}

	if reMCPOverlapPkg.MatchString(name) || strings.Contains(strings.ToLower(desc), "mcp (model context protocol) adapter") {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "mcp_overlap",
			Severity: "warning",
			Title:    "Overlaps with Kephal built-in MCP",
			TitleZH:  "与 Kephal 内置 MCP 管理重叠",
			Detail:   "Kephal already bridges MCP servers via builtin:mcp under the MCP tab. Installing a separate Pi MCP adapter may duplicate tools or read unmanaged host configs.",
			DetailZH: "Kephal 已在 MCP 标签页通过 builtin:mcp 隔离托管 MCP 服务；额外安装 Pi MCP 适配器可能导致工具重复或读取宿主配置。",
		})
	}

	lowName := strings.ToLower(name)
	lowDesc := strings.ToLower(desc)
	hasSkillHint := strings.Contains(lowName, "skill") || strings.Contains(lowDesc, "skill") || strings.Contains(lowDesc, "guidance") || strings.Contains(lowDesc, "best practices")
	for _, kw := range pkg.Keywords {
		lk := strings.ToLower(strings.TrimSpace(kw))
		if lk == "skills" || lk == "skill" || lk == "agent-skills" {
			hasSkillHint = true
		}
	}
	if hasSkillHint {
		caps = append(caps, "skills")
	}

	if rePureThemePkg.MatchString(name) && !hasSkillHint {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_themes_only",
			Severity: "error",
			Title:    "Terminal TUI theme / chrome only",
			TitleZH:  "仅面向终端 TUI 主题/状态栏",
			Detail:   "Kephal renders Pi inside a native desktop UI via headless RPC; terminal themes, footers, and keybindings have no effect here.",
			DetailZH: "Kephal 通过无头 RPC 渲染桌面对话界面，终端 TUI 主题、底部状态栏与终端快捷键不会在桌面端生效。",
		})
	} else if reTUIOverlayHint.MatchString(desc) || strings.Contains(lowName, "tui") || strings.Contains(lowName, "statusline") || strings.Contains(lowName, "glimpseui") {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_chrome_partial",
			Severity: "warning",
			Title:    "Contains terminal / custom UI elements",
			TitleZH:  "包含终端 TUI 或自定义窗口元素",
			Detail:   "Interactive confirm/select/input dialogs and notifications work in Kephal, but raw TUI widgets, status lines, and overlays are skipped in RPC mode.",
			DetailZH: "confirm/select/input 对话框与 notify 通知在 Kephal 中可用，但终端状态栏、TUI 小部件与浮层组件在无头 RPC 模式下将被忽略。",
		})
	}

	return finalizeCompatReport(issues, caps, nil, "", false, false, hardBlocked)
}

func analyzePackumentCompat(doc npmPackumentLatest) domain.PiCompatReport {
	var (
		issues      []domain.PiCompatIssue
		caps        []string
		seen        = map[string]bool{}
		hardBlocked bool
	)

	// 1. OS & CPU checks
	curOS := currentNPMOS()
	if len(doc.OS) > 0 && !matchesNPMPlatformList(doc.OS, curOS) {
		hardBlocked = true
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "os_mismatch",
			Severity: "error",
			Title:    fmt.Sprintf("Unsupported OS (%s)", curOS),
			TitleZH:  fmt.Sprintf("不支持当前操作系统（%s）", curOS),
			Detail:   fmt.Sprintf("Package declares os=%v, which excludes your current platform (%s).", doc.OS, curOS),
			DetailZH: fmt.Sprintf("该插件声明仅支持 os=%v，与当前系统（%s）不兼容。", doc.OS, curOS),
		})
	}
	curCPU := currentNPMCPU()
	if len(doc.CPU) > 0 && !matchesNPMPlatformList(doc.CPU, curCPU) {
		hardBlocked = true
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "cpu_mismatch",
			Severity: "error",
			Title:    fmt.Sprintf("Unsupported CPU architecture (%s)", curCPU),
			TitleZH:  fmt.Sprintf("不支持当前 CPU 架构（%s）", curCPU),
			Detail:   fmt.Sprintf("Package declares cpu=%v, which excludes your current architecture (%s).", doc.CPU, curCPU),
			DetailZH: fmt.Sprintf("该插件声明仅支持 cpu=%v，与当前架构（%s）不兼容。", doc.CPU, curCPU),
		})
	}

	// 2. Policy check: Anthropic-only provider bridge
	if isAnthropicOnlyPackage(doc.Name, doc.Description, doc.Keywords, doc.Dependencies, doc.PeerDependencies) {
		hardBlocked = true
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "anthropic_disallowed",
			Severity: "error",
			Title:    "Anthropic / Claude provider unsupported",
			TitleZH:  "不支持 Anthropic / Claude 供应商桥接",
			Detail:   "This package depends on Claude Agent SDK or provides an Anthropic model bridge, which is disabled by Kephal policy.",
			DetailZH: "该插件依赖 Claude Agent SDK 或提供 Anthropic 模型桥接，已被 Kephal 策略禁用（仅支持 OpenAI / Codex 与自定义兼容供应商）。",
		})
	}

	// 3. Pi manifest capabilities
	hasExt, hasSkills, hasPrompts, hasThemes := false, false, false, false
	hasPiKeyword := false
	for _, kw := range doc.Keywords {
		if strings.EqualFold(strings.TrimSpace(kw), "pi-package") {
			hasPiKeyword = true
			break
		}
	}
	if doc.Pi != nil {
		if len(doc.Pi.Extensions) > 0 {
			hasExt = true
			caps = append(caps, "extensions")
		}
		if len(doc.Pi.Skills) > 0 {
			hasSkills = true
			caps = append(caps, "skills")
		}
		if len(doc.Pi.Prompts) > 0 {
			hasPrompts = true
			caps = append(caps, "prompts")
		}
		if len(doc.Pi.Themes) > 0 {
			hasThemes = true
			caps = append(caps, "themes")
		}
	}
	if doc.Pi == nil && !hasPiKeyword {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "no_pi_manifest",
			Severity: "warning",
			Title:    "No explicit Pi package manifest",
			TitleZH:  "未声明显式 Pi 插件清单",
			Detail:   "package.json does not declare a `pi` manifest or `pi-package` keyword. Pi will only load it if it contains conventional extensions/, skills/, or prompts/ folders.",
			DetailZH: "package.json 未声明 `pi` 字段或 `pi-package` 关键词；仅当包内包含约定的 extensions/、skills/ 或 prompts/ 目录时才会被加载。",
		})
	}

	// 4. Themes / TUI dependencies
	if hasThemes && !hasExt && !hasSkills && !hasPrompts {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_themes_only",
			Severity: "error",
			Title:    "Terminal TUI theme pack only",
			TitleZH:  "纯终端 TUI 主题包",
			Detail:   "This package only provides Pi terminal themes, which do not apply to Kephal's native desktop interface.",
			DetailZH: "该插件仅提供 Pi 终端配色主题，在 Kephal 桌面界面中不会生效。",
		})
	} else if hasThemes {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_themes_ignored",
			Severity: "warning",
			Title:    "Bundled TUI themes are ignored",
			TitleZH:  "内含的终端主题将被忽略",
			Detail:   "Extensions, skills, and prompts from this package will load cleanly, while bundled Pi terminal themes are ignored in Kephal desktop UI.",
			DetailZH: "该插件的扩展、技能与提示词可正常挂载，但附带的 Pi 终端主题在 Kephal 桌面端不会生效。",
		})
	}

	depFinder := hasAnyDep(doc.Dependencies, doc.PeerDependencies)
	if tuiDeps := depFinder(func(k string) bool { return reTUIDep.MatchString(k) }); len(tuiDeps) > 0 {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_dependency",
			Severity: "warning",
			Title:    fmt.Sprintf("Depends on terminal UI library (%s)", strings.Join(tuiDeps, ", ")),
			TitleZH:  fmt.Sprintf("依赖终端 TUI 库（%s）", strings.Join(tuiDeps, ", ")),
			Detail:   "Custom terminal widgets, overlays, and footers are skipped in Kephal headless RPC mode; standard tools, hooks, and confirm/select/input dialogs still work.",
			DetailZH: "自定义终端小部件、浮层和底栏在无头 RPC 模式下将被跳过；标准工具、钩子与 confirm/select/input 对话框仍可正常工作。",
		})
	} else if reTUIOverlayHint.MatchString(doc.Description) && !hasSkills {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_chrome_partial",
			Severity: "warning",
			Title:    "Uses custom UI / terminal chrome",
			TitleZH:  "包含自定义界面或终端 TUI 元素",
			Detail:   "Kephal runs Pi over headless RPC. Core tools and prompt workflows work, while custom TUI widgets or native overlays may not render.",
			DetailZH: "Kephal 以无头 RPC 运行 Pi：核心工具与工作流可用，但自定义 TUI 小部件或独立终端浮层可能无法显示。",
		})
	}

	// 5. MCP adapter overlap
	if reMCPOverlapPkg.MatchString(doc.Name) || strings.Contains(strings.ToLower(doc.Description), "mcp (model context protocol) adapter") {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "mcp_overlap",
			Severity: "warning",
			Title:    "Overlaps with Kephal built-in MCP",
			TitleZH:  "与 Kephal 内置 MCP 管理重叠",
			Detail:   "Kephal already mounts managed MCP servers via builtin:mcp in the MCP tab. Installing another Pi MCP adapter can duplicate tools.",
			DetailZH: "Kephal 已在 MCP 标签页通过 builtin:mcp 隔离托管 MCP 服务；额外安装 MCP 适配器可能导致工具重复或冲突。",
		})
	}

	// 6. Lifecycle scripts & native addons
	hasPostinstall := false
	for _, scriptName := range []string{"preinstall", "install", "postinstall"} {
		if strings.TrimSpace(doc.Scripts[scriptName]) != "" {
			hasPostinstall = true
			break
		}
	}
	if hasPostinstall {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "postinstall_script",
			Severity: "warning",
			Title:    "Runs npm install script",
			TitleZH:  "包含 npm 安装生命周期脚本",
			Detail:   "Package defines preinstall/install/postinstall scripts that execute inside Kephal's isolated pi-store during npm install.",
			DetailZH: "该插件定义了 preinstall/install/postinstall 脚本，安装时会在 Kephal 隔离的 pi-store 中执行。",
		})
	}

	if nativeDeps := depFinder(func(k string) bool { return reNativeAddonDep.MatchString(k) }); len(nativeDeps) > 0 {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "native_addon",
			Severity: "warning",
			Title:    fmt.Sprintf("Native binary dependency (%s)", strings.Join(nativeDeps, ", ")),
			TitleZH:  fmt.Sprintf("包含原生二进制依赖（%s）", strings.Join(nativeDeps, ", ")),
			Detail:   fmt.Sprintf("Requires prebuilt binaries or local build toolchain for %s/%s during install.", curOS, curCPU),
			DetailZH: fmt.Sprintf("安装时可能需要 %s/%s 预编译二进制或本地 C/C++ 编译工具链。", curOS, curCPU),
		})
	}

	// 7. Helpful cross-agent info when package ships skills
	if hasSkills {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "cross_agent_skills",
			Severity: "info",
			Title:    "Bundled skills unpack across agents",
			TitleZH:  "内含 Skill 可跨 Agent 复用",
			Detail:   "Skills declared in this Pi package are unpacked by Kephal and can also be enabled for Codex, Claude, and AGY.",
			DetailZH: "该 Pi 插件声明的 Skill 会自动解包，除 Pi 外也可在 Codex、Claude 与 AGY 中按需启用。",
		})
	}

	reqNode := ""
	if doc.Engines != nil {
		reqNode = strings.TrimSpace(doc.Engines["node"])
	}
	return finalizeCompatReport(issues, caps, doc.OS, reqNode, hasPostinstall, true, hardBlocked)
}

// AnalyzeLocalPiPluginCompat performs fast static manifest + JS/TS API inspection on a local
// Pi extension file or directory (used for both pre-install local checks and installed Pi plugins).
func AnalyzeLocalPiPluginCompat(path string) *domain.PiCompatReport {
	clean := filepath.Clean(strings.TrimSpace(path))
	if clean == "" {
		return nil
	}
	st, err := os.Stat(clean)
	if err != nil {
		return nil
	}

	var (
		issues         []domain.PiCompatIssue
		seen           = map[string]bool{}
		capsMap        = map[string]bool{}
		requiredOS     []string
		requiredNode   string
		hasPostinstall bool
		hardBlocked    bool
	)

	var filesToScan []string
	if !st.IsDir() {
		if !isPiExtensionFile(clean) {
			return nil
		}
		capsMap["extensions"] = true
		filesToScan = append(filesToScan, clean)
	} else {
		if raw, err := os.ReadFile(filepath.Join(clean, "package.json")); err == nil {
			var doc npmPackumentLatest
			if json.Unmarshal(raw, &doc) == nil {
				baseRep := analyzePackumentCompat(doc)
				hardBlocked = baseRep.HardBlocked
				requiredOS = baseRep.RequiredOS
				requiredNode = baseRep.RequiredNode
				hasPostinstall = baseRep.HasPostinstall
				for _, c := range baseRep.Capabilities {
					capsMap[c] = true
				}
				for _, is := range baseRep.Issues {
					// On disk we inspect actual folders/files, so don't emit false no_pi_manifest
					// when conventional extensions/ or index.ts exist.
					if is.Code == "no_pi_manifest" {
						continue
					}
					addCompatIssue(&issues, seen, is)
				}
			}
		}

		meta := inspectPiPluginMeta(clean, false, false)
		for _, ex := range meta.NativeExtras {
			capsMap[ex] = true
		}
		if len(scanSkillRoot(filepath.Join(clean, "skills"), domain.OriginVortex)) > 0 || len(meta.SkillRoots) > 0 {
			capsMap["skills"] = true
		}

		// Collect up to maxCompatScanFiles JS/TS source files outside node_modules / tests.
		_ = filepath.WalkDir(clean, func(p string, d fs.DirEntry, werr error) error {
			if werr != nil {
				return nil
			}
			if d.IsDir() {
				name := strings.ToLower(d.Name())
				if name == "node_modules" || name == ".git" || name == "test" || name == "tests" || name == "__tests__" || name == "docs" || name == "examples" {
					return filepath.SkipDir
				}
				return nil
			}
			ext := strings.ToLower(filepath.Ext(d.Name()))
			if ext == ".ts" || ext == ".tsx" || ext == ".js" || ext == ".jsx" || ext == ".mjs" || ext == ".cjs" {
				filesToScan = append(filesToScan, p)
				if len(filesToScan) >= maxCompatScanFiles {
					return fs.SkipAll
				}
			}
			return nil
		})
	}

	var (
		usesTools       bool
		usesCommands    bool
		usesHooks       bool
		usesDialogs     bool
		usesNotify      bool
		usesCustomTUI   bool
		usesChromeTUI   bool
		usesShortcuts   bool
		usesRawTTY      bool
		usesAnthropicPr bool
	)

	for _, fpath := range filesToScan {
		f, err := os.Open(fpath)
		if err != nil {
			continue
		}
		raw, _ := io.ReadAll(io.LimitReader(f, maxCompatFileBytes))
		_ = f.Close()
		src := string(raw)
		if rePiRegisterTool.MatchString(src) {
			usesTools = true
		}
		if rePiRegisterCommand.MatchString(src) {
			usesCommands = true
		}
		if rePiLifecycleHook.MatchString(src) {
			usesHooks = true
		}
		if rePiUIDialog.MatchString(src) {
			usesDialogs = true
		}
		if rePiUINotify.MatchString(src) {
			usesNotify = true
		}
		if rePiUICustom.MatchString(src) {
			usesCustomTUI = true
		}
		if rePiUIChrome.MatchString(src) {
			usesChromeTUI = true
		}
		if rePiRegisterShortcut.MatchString(src) {
			usesShortcuts = true
		}
		if reRawTTY.MatchString(src) {
			usesRawTTY = true
		}
		if reRegisterProviderAnth.MatchString(src) || strings.Contains(src, "@anthropic-ai/claude-agent-sdk") {
			usesAnthropicPr = true
		}
	}

	if usesTools {
		capsMap["tools"] = true
	}
	if usesCommands {
		capsMap["commands"] = true
	}
	if usesHooks {
		capsMap["hooks"] = true
	}
	if usesDialogs {
		capsMap["dialogs"] = true
	}
	if usesNotify {
		capsMap["notify"] = true
	}

	if usesAnthropicPr {
		hardBlocked = true
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "anthropic_disallowed",
			Severity: "error",
			Title:    "Registers Anthropic / Claude provider",
			TitleZH:  "注册了被禁用的 Anthropic / Claude 供应商",
			Detail:   "Source code registers an Anthropic/Claude provider or uses claude-agent-sdk, which is disallowed in Kephal.",
			DetailZH: "源码中检测到注册 Anthropic / Claude 模型供应商或使用 claude-agent-sdk，Kephal 已禁用 Anthropic 供应商。",
		})
	}
	if usesRawTTY {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "raw_tty_required",
			Severity: "error",
			Title:    "Requires raw terminal stdin (setRawMode)",
			TitleZH:  "依赖原始终端 TTY 输入（setRawMode）",
			Detail:   "Extension directly manipulates terminal raw mode, which is unavailable in Kephal headless RPC sessions.",
			DetailZH: "扩展直接操作原始终端输入模式（setRawMode），在 Kephal 无头 RPC 会话中不可用。",
		})
	}
	if usesCustomTUI {
		sev := "warning"
		if !usesTools && !usesCommands && !usesHooks && !capsMap["skills"] && !capsMap["prompts"] {
			sev = "error"
		}
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_custom_overlay",
			Severity: sev,
			Title:    "Uses custom terminal TUI component (ctx.ui.custom)",
			TitleZH:  "调用了自定义终端 TUI 组件（ctx.ui.custom）",
			Detail:   "Custom raw-TTY overlays via ctx.ui.custom() cannot render inside Kephal desktop UI; standard tools/hooks/dialogs still work if present.",
			DetailZH: "通过 ctx.ui.custom() 绘制的终端交互浮层无法在 Kephal 桌面端渲染；若包含工具/钩子/标准对话框则那些部分仍可用。",
		})
	}
	if usesChromeTUI {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_chrome_ignored",
			Severity: "warning",
			Title:    "Terminal status/widget calls ignored",
			TitleZH:  "终端状态栏/小部件调用将被静默忽略",
			Detail:   "Calls such as ctx.ui.setStatus / setWidget / setFooter / setTheme are safely ignored in Kephal RPC mode; agent tools & lifecycle hooks remain fully functional.",
			DetailZH: "ctx.ui.setStatus / setWidget / setFooter / setTheme 等终端装饰调用在桌面端会被安全忽略，不影响核心工具与钩子运行。",
		})
	}
	if usesShortcuts {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_shortcuts_ignored",
			Severity: "info",
			Title:    "Terminal keyboard shortcuts inactive",
			TitleZH:  "终端快捷键在桌面端不生效",
			Detail:   "pi.registerShortcut() bindings apply only in terminal TUI mode.",
			DetailZH: "pi.registerShortcut() 注册的终端快捷键仅在独立 CLI TUI 模式下生效。",
		})
	}

	if capsMap["themes"] && !capsMap["extensions"] && !capsMap["skills"] && !capsMap["prompts"] {
		addCompatIssue(&issues, seen, domain.PiCompatIssue{
			Code:     "tui_themes_only",
			Severity: "error",
			Title:    "Terminal TUI theme pack only",
			TitleZH:  "纯终端 TUI 主题包",
			Detail:   "Contains only terminal themes, which have no visual effect in Kephal desktop UI.",
			DetailZH: "仅包含终端主题文件，在 Kephal 桌面端无视觉效果。",
		})
	}

	capOrder := []string{"extensions", "tools", "commands", "hooks", "dialogs", "notify", "skills", "prompts", "themes"}
	var caps []string
	for _, k := range capOrder {
		if capsMap[k] {
			caps = append(caps, k)
		}
	}

	rep := finalizeCompatReport(issues, caps, requiredOS, requiredNode, hasPostinstall, true, hardBlocked)
	return &rep
}

func fetchNPMPackumentLatest(ctx context.Context, pkgName string) (npmPackumentLatest, error) {
	name := strings.TrimSpace(pkgName)
	if name == "" {
		return npmPackumentLatest{}, fmt.Errorf("%w: npm package name is required", domain.ErrInvalid)
	}
	cacheKey := strings.ToLower(name)
	packumentCacheMu.Lock()
	if cached, ok := packumentCache[cacheKey]; ok && time.Since(cached.fetchedAt) < compatCacheTTL {
		packumentCacheMu.Unlock()
		return cached.doc, nil
	}
	packumentCacheMu.Unlock()

	// Scoped packages like `@scope/pkg` require literal slash for `/latest` endpoint on registry.npmjs.org.
	escapedPath := escapeNPMPackagePath(name)
	endpoint := strings.TrimRight(piRegistryBaseURL, "/") + "/" + escapedPath + "/latest"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return npmPackumentLatest{}, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "Vortex-Pi-Marketplace/1.0")

	resp, err := piMarketHTTP.Do(req)
	if err != nil {
		return npmPackumentLatest{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return npmPackumentLatest{}, fmt.Errorf("%w: npm package %q not found", domain.ErrNotFound, name)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return npmPackumentLatest{}, fmt.Errorf("npm registry returned HTTP %d for %q", resp.StatusCode, name)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return npmPackumentLatest{}, err
	}
	var doc npmPackumentLatest
	if err := json.Unmarshal(raw, &doc); err != nil {
		return npmPackumentLatest{}, fmt.Errorf("invalid npm metadata for %q: %w", name, err)
	}

	packumentCacheMu.Lock()
	packumentCache[cacheKey] = cachedPackument{doc: doc, fetchedAt: time.Now()}
	packumentCacheMu.Unlock()
	return doc, nil
}

func escapeNPMPackagePath(pkg string) string {
	parts := strings.Split(strings.Trim(pkg, "/"), "/")
	for i, p := range parts {
		parts[i] = url.PathEscape(p)
	}
	return strings.Join(parts, "/")
}

func fetchGitHubPackageJSON(ctx context.Context, repoPath string) (npmPackumentLatest, bool) {
	parts := strings.Split(strings.Trim(repoPath, "/"), "/")
	if len(parts) < 2 {
		return npmPackumentLatest{}, false
	}
	owner, repo := url.PathEscape(parts[0]), url.PathEscape(parts[1])
	for _, ref := range []string{"HEAD", "main", "master"} {
		endpoint := fmt.Sprintf("%s/%s/%s/%s/package.json", strings.TrimRight(piGitHubRawBase, "/"), owner, repo, ref)
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
		if err != nil {
			continue
		}
		req.Header.Set("User-Agent", "Vortex-Pi-Marketplace/1.0")
		resp, err := piMarketHTTP.Do(req)
		if err != nil {
			continue
		}
		raw, rerr := io.ReadAll(io.LimitReader(resp.Body, 512<<10))
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusOK || rerr != nil {
			continue
		}
		var doc npmPackumentLatest
		if json.Unmarshal(raw, &doc) == nil {
			return doc, true
		}
	}
	return npmPackumentLatest{}, false
}

// looksLikeBareNPMPackageName detects shorthand package names such as `@scope/pkg` or `pi-web-access`
// (excluding local paths with path separators, Windows drive letters, or file extensions).
func looksLikeBareNPMPackageName(src string) bool {
	s := strings.TrimSpace(src)
	if s == "" || isRemotePiPackageSource(s) {
		return false
	}
	if strings.HasPrefix(s, ".") || strings.HasPrefix(s, "/") || strings.HasPrefix(s, `\`) || strings.HasPrefix(s, "~") {
		return false
	}
	if len(s) >= 2 && s[1] == ':' {
		return false
	}
	if strings.Contains(s, `\`) || strings.ContainsAny(s, " \t") {
		return false
	}
	if isPiExtensionFile(s) {
		return false
	}
	if strings.HasPrefix(s, "@") {
		return strings.Count(s, "/") == 1
	}
	return !strings.Contains(s, "/")
}

// CheckPiPluginCompatibility inspects any Pi plugin source (`npm:...`, bare npm package name,
// `git:...`, GitHub URL, or local file/directory) BEFORE installing and produces a full
// Vortex compatibility report + installed status.
func CheckPiPluginCompatibility(ctx context.Context, source, home string, installed []domain.ManagedPlugin) (domain.PiCompatCheckResult, error) {
	src := strings.TrimSpace(source)
	if src == "" {
		return domain.PiCompatCheckResult{}, fmt.Errorf("%w: Pi plugin source is required", domain.ErrInvalid)
	}
	if strings.HasPrefix(src, "-") {
		return domain.PiCompatCheckResult{}, fmt.Errorf("%w: invalid Pi plugin source %q", domain.ErrInvalid, src)
	}

	res := domain.PiCompatCheckResult{Source: src}
	applyInstalled := func(name, canonicalSource string) {
		wantID := strings.ToLower(Slugify(name))
		wantSrc := normalizePiSourceKey(canonicalSource)
		for _, pl := range installed {
			if (wantSrc != "" && normalizePiSourceKey(pl.Source) == wantSrc) ||
				(wantID != "" && strings.EqualFold(pl.ID, wantID)) ||
				(name != "" && strings.EqualFold(strings.TrimSpace(pl.Name), strings.TrimSpace(name))) {
				res.AlreadyInstalled = true
				res.InstalledKey = ManagedPluginKey(pl.ID)
				res.InstalledVersion = pl.Version
				return
			}
		}
	}

	// 1. npm package (`npm:@scope/pkg[@ver]` or bare npm package name that does not exist locally)
	pkgName := parsePiNpmPackageName(src)
	if pkgName == "" && looksLikeBareNPMPackageName(src) {
		if _, statErr := os.Stat(src); statErr != nil {
			pkgName = parsePiNpmPackageName("npm:" + src)
			res.Source = "npm:" + src
		}
	}
	if pkgName != "" {
		doc, err := fetchNPMPackumentLatest(ctx, pkgName)
		if err != nil {
			return domain.PiCompatCheckResult{}, err
		}
		res.Name = firstNonEmpty(doc.Name, pkgName)
		res.Version = doc.Version
		res.Description = doc.Description
		res.Author = parseNPMAuthor(doc.Author)
		res.License = parseNPMLicense(doc.License)
		res.HomepageURL = cleanExternalRepoURL(doc.Homepage)
		res.RepositoryURL = parseNPMRepoURL(doc.Repository)
		res.NPMURL = "https://www.npmjs.com/package/" + res.Name
		if doc.Dist != nil {
			res.UnpackedBytes = doc.Dist.UnpackedSize
		}
		res.Compat = analyzePackumentCompat(doc)
		applyInstalled(res.Name, res.Source)
		return res, nil
	}

	// 2. Remote git / GitHub URL
	if host, repoPath, ok := parsePiGitHostPath(src); ok {
		res.Name = filepath.Base(repoPath)
		if strings.EqualFold(host, "github.com") {
			res.RepositoryURL = "https://github.com/" + repoPath
			if doc, found := fetchGitHubPackageJSON(ctx, repoPath); found {
				if doc.Name != "" {
					res.Name = doc.Name
				}
				res.Version = doc.Version
				res.Description = doc.Description
				res.Author = parseNPMAuthor(doc.Author)
				res.License = parseNPMLicense(doc.License)
				res.HomepageURL = cleanExternalRepoURL(doc.Homepage)
				res.Compat = analyzePackumentCompat(doc)
				applyInstalled(res.Name, res.Source)
				return res, nil
			}
		}
		res.Compat = domain.PiCompatReport{
			Level:     domain.PiCompatUnknown,
			Summary:   "Remote Git repo — full static inspection will run after cloning into isolated store",
			SummaryZH: "远程 Git 仓库 · 克隆到私有隔离目录后将自动执行源码静态兼容检测",
			Inspected: false,
			Issues: []domain.PiCompatIssue{{
				Code:     "git_uninspected",
				Severity: "info",
				Title:    "No public package.json found before clone",
				TitleZH:  "安装前未读取到公开 package.json",
				Detail:   "Could not fetch package.json remotely. Installing will clone privately inside Kephal's pi-store without modifying host ~/.pi/agent.",
				DetailZH: "未能远程读取仓库的 package.json；安装过程将完全隔离在 Kephal 私有 pi-store 中，不会修改宿主 ~/.pi/agent。",
			}},
		}
		applyInstalled(res.Name, res.Source)
		return res, nil
	}

	// 3. Local file or directory
	expanded := src
	if strings.HasPrefix(expanded, "~/") || strings.HasPrefix(expanded, `~\`) {
		h := strings.TrimSpace(home)
		if h == "" {
			h, _ = os.UserHomeDir()
		}
		if h != "" {
			expanded = filepath.Join(h, expanded[2:])
		}
	}
	up, ok := InspectPluginPath(expanded, domain.OriginVortex)
	if !ok {
		return domain.PiCompatCheckResult{}, fmt.Errorf("%w: no valid Pi extension or plugin manifest found at %s", domain.ErrInvalid, expanded)
	}
	res.Name = up.Item.Name
	res.Version = up.Item.Version
	res.Description = up.Item.Description
	if rep := AnalyzeLocalPiPluginCompat(up.Item.Path); rep != nil {
		res.Compat = *rep
	} else {
		res.Compat = domain.PiCompatReport{
			Level:     domain.PiCompatCompatible,
			Summary:   "Local plugin ready for isolated import",
			SummaryZH: "本地插件可安全导入隔离目录",
			Inspected: true,
		}
	}
	applyInstalled(res.Name, res.Source)
	return res, nil
}
