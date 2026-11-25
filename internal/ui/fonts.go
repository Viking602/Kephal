package ui

import (
	_ "embed"
	"runtime"
	"slices"
	"strings"
	"sync"

	"github.com/egoist/mygo/ui"
)

// bundledMonoFont is the embedded OpenSI Mono family (https://github.com/auraunii/opensi-fonts).
// It remains registered as an optional bundled code font in Settings, while the default code
// font follows the OS system monospace stack (matching the ChatGPT desktop client).
const bundledMonoFont = "OpenSI Mono"

// defaultUIFont is the proportional system UI font stack for prose, labels, and controls,
// aligned with the ChatGPT desktop client:
//   - macOS: SF Pro (system-ui via Core Text) + PingFang SC
//   - Windows: Segoe UI (system-ui via DirectWrite) + Microsoft YaHei UI
//   - Linux: desktop system UI sans + Noto Sans CJK SC
const defaultUIFont = "system-ui, Microsoft YaHei UI, PingFang SC, Noto Sans CJK SC"

// defaultCodeFont is the system monospace font stack for code blocks, inline code, commands,
// paths, editor, diff, and terminal, aligned with the ChatGPT desktop client:
//   - macOS: SF Mono (ui-monospace via Core Text) + PingFang SC
//   - Windows: Cascadia Mono / Consolas (ui-monospace via DirectWrite) + Microsoft YaHei UI
//   - Linux: fontconfig monospace + Noto Sans CJK SC
const defaultCodeFont = "ui-monospace, monospace, Microsoft YaHei UI, PingFang SC, Noto Sans CJK SC"

// defaultAppFont aliases defaultCodeFont for any fallback sites without a resolved palette.
const defaultAppFont = defaultCodeFont

const (
	defaultChatFontSize = 14
	minChatFontSize     = 12
	maxChatFontSize     = 18
)

var chatFontSizePresets = []int{13, 14, 15, 16}

//go:embed "fonts/OpenSI Mono - Regular.ttf"
var openSIMonoRegularTTF []byte

//go:embed "fonts/OpenSI Mono - Bold.ttf"
var openSIMonoBoldTTF []byte

var registerAppFontsOnce sync.Once

func ensureAppFontsRegistered() {
	registerAppFontsOnce.Do(func() {
		_ = ui.RegisterFont(openSIMonoRegularTTF, bundledMonoFont)
		_ = ui.RegisterFont(openSIMonoBoldTTF, bundledMonoFont)
	})
}

func init() {
	ensureAppFontsRegistered()
}

// normalizeFontPref canonicalizes a user-configured font preference.
// Empty or generic system aliases map to "" (follow system default).
func normalizeFontPref(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.Trim(s, `"'`)
	s = strings.TrimSpace(s)
	switch strings.ToLower(s) {
	case "", "system", "default", "auto", "system-ui", "ui-sans-serif", "-apple-system", "monospace", "ui-monospace":
		return ""
	}
	return s
}

// resolveUIFontStack returns the active proportional UI font family list.
// When custom is empty, it returns the native system UI stack.
// When custom is set, it appends the system UI + CJK fallback so mixed CJK/Latin stays crisp.
func resolveUIFontStack(custom string) string {
	c := normalizeFontPref(custom)
	if c == "" {
		return defaultUIFont
	}
	if strings.Contains(strings.ToLower(c), "system-ui") {
		return c
	}
	return c + ", " + defaultUIFont
}

// resolveCodeFontStack returns the active monospace/code font family list.
// When custom is empty, it returns the native system monospace stack.
// When custom is set, it appends the system monospace + CJK fallback.
func resolveCodeFontStack(custom string) string {
	c := normalizeFontPref(custom)
	if c == "" {
		return defaultCodeFont
	}
	lower := strings.ToLower(c)
	if strings.Contains(lower, "ui-monospace") || strings.Contains(lower, "monospace") {
		return c
	}
	return c + ", " + defaultCodeFont
}

// normalizeChatFontSize returns the effective base reading size in DIPs.
func normalizeChatFontSize(sz int) int {
	if sz <= 0 {
		return defaultChatFontSize
	}
	if sz < minChatFontSize {
		return minChatFontSize
	}
	if sz > maxChatFontSize {
		return maxChatFontSize
	}
	return sz
}

func systemUIFontSubtitle(zh bool) string {
	switch runtime.GOOS {
	case "darwin":
		if zh {
			return "SF Pro · 苹方"
		}
		return "SF Pro · PingFang SC"
	case "windows":
		if zh {
			return "Segoe UI · 微软雅黑"
		}
		return "Segoe UI · Microsoft YaHei UI"
	default:
		if zh {
			return "系统界面无衬线字体"
		}
		return "System sans-serif"
	}
}

func systemCodeFontSubtitle(zh bool) string {
	switch runtime.GOOS {
	case "darwin":
		return "SF Mono"
	case "windows":
		return "Cascadia Mono · Consolas"
	default:
		if zh {
			return "系统等宽字体"
		}
		return "System monospace"
	}
}

func (s *desktop) uiFontFamily() string {
	return resolveUIFontStack(s.prefs.UIFont)
}

func (s *desktop) codeFontFamily() string {
	return resolveCodeFontStack(s.prefs.CodeFont)
}

func (s *desktop) chatFontSize() float32 {
	return float32(normalizeChatFontSize(s.prefs.ChatFontSize))
}

type fontPickerOption struct {
	Name       string
	Monospaced bool
	Bundled    bool
}

var (
	installedFontsOnce sync.Once
	installedFontsList []ui.FontFamily
)

// installedFontFamilies lazily loads available app + OS font families.
// Never call during startup; invoke only when opening font pickers or in tests.
func installedFontFamilies() []ui.FontFamily {
	installedFontsOnce.Do(func() {
		ensureAppFontsRegistered()
		raw := ui.FontFamilies()
		filtered := make([]ui.FontFamily, 0, len(raw))
		for _, fam := range raw {
			if isSymbolOrHiddenFont(fam.Name) {
				continue
			}
			filtered = append(filtered, fam)
		}
		installedFontsList = filtered
	})
	return installedFontsList
}

func isSymbolOrHiddenFont(name string) bool {
	n := strings.TrimSpace(name)
	if n == "" || strings.HasPrefix(n, ".") || strings.HasPrefix(n, "@") {
		return true
	}
	lower := strings.ToLower(n)
	switch lower {
	case "symbol", "marlett", "webdings", "wingdings", "wingdings 2", "wingdings 3",
		"ms outlook", "mt extra", "hololens mdl2 assets", "segoe mdl2 assets",
		"segoe fluent icons", "segoe ui symbol", "segoe ui emoji", "segoe ui historic",
		"apple color emoji", "apple symbols", "zapf dingbats", "noto color emoji",
		"sans serif collection":
		return true
	}
	if strings.Contains(lower, "emoji") || strings.Contains(lower, "mdl2") || strings.Contains(lower, "dingbat") {
		return true
	}
	return false
}

var curatedUIFontNames = []string{
	"SF Pro Text",
	"SF Pro Display",
	"PingFang SC",
	"Segoe UI Variable Text",
	"Segoe UI Variable",
	"Segoe UI",
	"Microsoft YaHei UI",
	"Microsoft YaHei",
	"HarmonyOS Sans SC",
	"MiSans",
	"Inter",
	"Noto Sans SC",
	"Noto Sans CJK SC",
	"Source Han Sans SC",
	"Sarasa UI SC",
	"Helvetica Neue",
	"Hiragino Sans GB",
	"Ubuntu",
	"Cantarell",
	"Arial",
}

var curatedCodeFontNames = []string{
	"SF Mono",
	"Cascadia Mono",
	"Cascadia Code",
	"JetBrains Mono",
	"Menlo",
	"Consolas",
	"Fira Code",
	"Maple Mono",
	"Maple Mono NF CN",
	"Sarasa Mono SC",
	"Iosevka",
	"Source Code Pro",
	"Roboto Mono",
	"Hack",
	"Monaco",
	"Ubuntu Mono",
	"DejaVu Sans Mono",
	bundledMonoFont,
}

// buildFontPickerOptions partitions installed fonts into curated recommendations and
// remaining installed families, filtered by query.
func buildFontPickerOptions(fams []ui.FontFamily, codeOnly bool, query string) (recommended, others []fontPickerOption) {
	q := strings.ToLower(strings.TrimSpace(query))
	byLower := make(map[string]ui.FontFamily, len(fams))
	for _, fam := range fams {
		key := strings.ToLower(fam.Name)
		if _, exists := byLower[key]; !exists {
			byLower[key] = fam
		}
	}

	curated := curatedUIFontNames
	if codeOnly {
		curated = curatedCodeFontNames
	}
	seen := make(map[string]bool, len(curated))
	for _, name := range curated {
		key := strings.ToLower(name)
		fam, ok := byLower[key]
		if !ok {
			continue
		}
		seen[key] = true
		if q != "" && !strings.Contains(key, q) {
			continue
		}
		recommended = append(recommended, fontPickerOption{
			Name:       fam.Name,
			Monospaced: fam.Monospaced,
			Bundled:    fam.Registered,
		})
	}

	for _, fam := range fams {
		key := strings.ToLower(fam.Name)
		if seen[key] {
			continue
		}
		if codeOnly {
			// Show monospaced & bundled fonts by default; when searching, also allow matching
			// patched/Nerd fonts whose OS monospaced flag may not be set.
			if !fam.Monospaced && !fam.Registered {
				if q == "" || !strings.Contains(key, q) {
					continue
				}
			}
		} else if fam.Monospaced && q == "" {
			// Keep the proportional UI font list uncluttered unless explicitly searched.
			continue
		}
		if q != "" && !strings.Contains(key, q) {
			continue
		}
		others = append(others, fontPickerOption{
			Name:       fam.Name,
			Monospaced: fam.Monospaced,
			Bundled:    fam.Registered,
		})
	}

	slices.SortFunc(others, func(a, b fontPickerOption) int {
		if a.Monospaced != b.Monospaced {
			if codeOnly {
				if a.Monospaced {
					return -1
				}
				return 1
			}
		}
		return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})
	return recommended, others
}
