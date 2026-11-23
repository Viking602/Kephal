package ui

import (
	_ "embed"
	"sync"

	"github.com/egoist/mygo/ui"
)

// defaultAppFont is the bundled OpenSI Mono family (https://github.com/auraunii/opensi-fonts).
// It is the monospace voice of the UI: code, commands, paths, token counts, durations and
// other numbers (every explicit .Font(defaultAppFont) call), plus the editor and terminal.
const defaultAppFont = "OpenSI Mono"

// defaultUIFont is the proportional family for prose, labels and controls. Setting all UI
// text in a monospace Latin face made every Chinese line mix fixed-width Latin with
// proportional CJK fallback glyphs of a different weight and x-height; the system UI face
// plus a matching CJK UI face keeps mixed zh/en text on one rhythm. The list resolves to
// Segoe UI + Microsoft YaHei UI on Windows and the system font + PingFang SC on macOS.
const defaultUIFont = "system-ui, Microsoft YaHei UI, PingFang SC, Noto Sans CJK SC"

//go:embed "fonts/OpenSI Mono - Regular.ttf"
var openSIMonoRegularTTF []byte

//go:embed "fonts/OpenSI Mono - Bold.ttf"
var openSIMonoBoldTTF []byte

var registerAppFontsOnce sync.Once

func ensureAppFontsRegistered() {
	registerAppFontsOnce.Do(func() {
		_ = ui.RegisterFont(openSIMonoRegularTTF, defaultAppFont)
		_ = ui.RegisterFont(openSIMonoBoldTTF, defaultAppFont)
	})
}

func init() {
	ensureAppFontsRegistered()
}
