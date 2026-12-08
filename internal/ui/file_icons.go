package ui

import (
	"fmt"
	"math"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo"
	mmd "github.com/egoist/mygo/kephalimage/markdown"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	mdparser "github.com/egoist/mygo/ui/markdown/parser"
	"github.com/lobehub/lobe-mygo/pkg/code"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// File-type marks share paired inks for light and dark surfaces. Badge fills
// are separate from line colors so their inset letters keep the same polarity.
const fileIconSVGStart = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
<style>
:root {
    --blue: #406DA7; --sky: #316B97; --sky-detail: #5180A4; --cyan: #207486;
    --teal: #247569; --green: #357953; --violet: #73539F; --pink: #A34376;
    --orange: #AA5234; --gold: #916422; --red: #A8424C;
    --slate: #5B6B80; --slate-detail: #728095;
    --folder-tab: #3C689B; --folder-face: #5B82AD;
    --blue-badge: #36638E; --gold-badge: #D8B458; --teal-badge: #25695F;
    --orange-badge: #A44C34; --red-badge: #A2444F; --violet-badge: #62618D;
}
@media (prefers-color-scheme: dark) {
    :root {
        --blue: #9ABAE9; --sky: #8ABEE1; --sky-detail: #A2CBE6; --cyan: #82C5D5;
        --teal: #81C6B8; --green: #8DCAA4; --violet: #B9ADE2; --pink: #DBA4C5;
        --orange: #E8A686; --gold: #D9BF7C; --red: #E2A0A7;
        --slate: #A9B7CD; --slate-detail: #C2CCDC;
        --folder-tab: #8BABD5; --folder-face: #A9C5E6;
        --blue-badge: #6388B2; --gold-badge: #DABE79; --teal-badge: #4A8279;
        --orange-badge: #AD674D; --red-badge: #AC6670; --violet-badge: #7B72A0;
    }
}
</style>`

func fileTypeIcon(shapes string) *ui.SVG {
	return ui.MustParseSVG([]byte(fileIconSVGStart + shapes + "</svg>"))
}

// Parsed once. MyGo selects the SVG color scheme for both Image and Painter.Image.
var (
	fileIconGo = fileTypeIcon(`
		<path d="M11.3 9.2A4.5 4.5 0 1 0 11.6 12.6H7.6" stroke="var(--cyan)" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>
		<ellipse cx="17.6" cy="12" rx="4.2" ry="4.5" stroke="var(--cyan)" stroke-width="2.6"/>`)

	fileIconTS = fileTypeIcon(`
		<rect x="2" y="2" width="20" height="20" rx="4" fill="var(--blue-badge)"/>
		<path d="M5.2 10.5H12.2M8.7 10.5V18.3" stroke="#FFFFFF" stroke-width="2.1" stroke-linecap="round"/>
		<path d="M18.6 11.7C18 10.8 17 10.4 15.9 10.5C14.5 10.6 13.7 11.4 13.7 12.4C13.7 13.5 14.5 14 16.1 14.4C17.7 14.8 18.8 15.4 18.8 16.7C18.8 17.9 17.6 18.7 16 18.7C14.6 18.7 13.6 18.1 13 17.2" stroke="#FFFFFF" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconJS = fileTypeIcon(`
		<rect x="2" y="2" width="20" height="20" rx="4" fill="var(--gold-badge)"/>
		<path d="M10.4 10.3V16.1C10.4 17.6 9.4 18.6 7.9 18.6C6.8 18.6 6 18.1 5.5 17.3" stroke="#1E293B" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/>
		<path d="M18.6 11.7C18 10.8 17 10.4 15.9 10.5C14.5 10.6 13.7 11.4 13.7 12.4C13.7 13.5 14.5 14 16.1 14.4C17.7 14.8 18.8 15.4 18.8 16.7C18.8 17.9 17.6 18.7 16 18.7C14.6 18.7 13.6 18.1 13 17.2" stroke="#1E293B" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconTSX = fileTypeIcon(`
		<circle cx="12" cy="12" r="2.2" fill="var(--blue)"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" stroke="var(--blue)" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(60 12 12)" stroke="var(--blue)" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(120 12 12)" stroke="var(--blue)" stroke-width="1.7"/>`)

	fileIconJSX = fileTypeIcon(`
		<circle cx="12" cy="12" r="2.2" fill="var(--cyan)"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" stroke="var(--cyan)" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(60 12 12)" stroke="var(--cyan)" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(120 12 12)" stroke="var(--cyan)" stroke-width="1.7"/>`)

	fileIconVue = fileTypeIcon(`
		<polygon points="1.8,4 6.2,4 12,14 17.8,4 22.2,4 12,21.4" fill="var(--green)"/>
		<polygon points="6.2,4 9.7,4 12,8 14.3,4 17.8,4 12,14" fill="#35495E"/>`)

	fileIconSvelte = fileTypeIcon(`
		<path d="M16.8 4.4C14.7 2.8 11.7 3 9.8 4.7L6.3 7.8C4.8 9.2 4.4 11.4 5.3 13.2C4.6 15.1 5.2 17.4 7 18.8C9.1 20.4 12.1 20.2 14 18.5L17.5 15.4C19 14 19.4 11.8 18.5 10C19.2 8.1 18.6 5.8 16.8 4.4Z" stroke="var(--orange)" stroke-width="2.2" stroke-linejoin="round"/>
		<path d="M9.6 14.5C8.5 13.7 8.4 12.1 9.4 11.2L12.8 8.2C13.7 7.4 15.1 7.5 15.9 8.3" stroke="var(--orange)" stroke-width="2" stroke-linecap="round"/>
		<path d="M14.4 9.5C15.5 10.3 15.6 11.9 14.6 12.8L11.2 15.8C10.3 16.6 8.9 16.5 8.1 15.7" stroke="var(--orange)" stroke-width="2" stroke-linecap="round"/>`)

	fileIconHTML = fileTypeIcon(`
		<path d="M8.5 7 3.2 12l5.3 5M15.5 7l5.3 5-5.3 5M13.6 5.2 10.4 18.8" stroke="var(--orange)" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconCSS = fileTypeIcon(`
		<path d="M9.5 4.2 7.2 19.8M16.8 4.2 14.5 19.8M4.5 9.2h15.6M3.9 14.8h15.6" stroke="var(--blue)" stroke-width="2.3" stroke-linecap="round"/>`)

	fileIconSCSS = fileTypeIcon(`
		<path d="M9.5 4.2 7.2 19.8M16.8 4.2 14.5 19.8M4.5 9.2h15.6M3.9 14.8h15.6" stroke="var(--pink)" stroke-width="2.3" stroke-linecap="round"/>`)

	fileIconJSON = fileTypeIcon(`
		<path d="M8.8 4.5C6.8 4.5 6.2 5.7 6.2 7.5V9.5C6.2 10.8 5.2 11.7 3.8 12C5.2 12.3 6.2 13.2 6.2 14.5V16.5C6.2 18.3 6.8 19.5 8.8 19.5" stroke="var(--gold)" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>
		<path d="M15.2 4.5C17.2 4.5 17.8 5.7 17.8 7.5V9.5C17.8 10.8 18.8 11.7 20.2 12C18.8 12.3 17.8 13.2 17.8 14.5V16.5C17.8 18.3 17.2 19.5 15.2 19.5" stroke="var(--gold)" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconMarkdown = fileTypeIcon(`
		<rect x="2" y="4.5" width="20" height="15" rx="2.8" stroke="var(--blue)" stroke-width="2"/>
		<path d="M5.5 15.2V8.8l3.1 3.6 3.1-3.6v6.4" stroke="var(--blue)" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>
		<path d="M16.8 8.8v6.2m0 0-2.2-2.2m2.2 2.2 2.2-2.2" stroke="var(--blue)" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconPython = fileTypeIcon(`
		<path d="M11.9 3C8.5 3 8.8 4.5 8.8 4.5V6.6H12.1V7.3H7.4C7.4 7.3 5 7 5 10.5C5 14 7 13.9 7 13.9H8.3V12.2C8.3 12.2 8.2 10.2 10.3 10.2H13.7C13.7 10.2 15.6 10.2 15.6 8.3V5.1C15.6 5.1 15.9 3 11.9 3Z" fill="var(--blue-badge)"/>
		<circle cx="10.2" cy="5.1" r="0.9" fill="#FFFFFF"/>
		<path d="M12.1 21C15.5 21 15.2 19.5 15.2 19.5V17.4H11.9V16.7H16.6C16.6 16.7 19 17 19 13.5C19 10 17 10.1 17 10.1H15.7V11.8C15.7 11.8 15.8 13.8 13.7 13.8H10.3C10.3 13.8 8.4 13.8 8.4 15.7V18.9C8.4 18.9 8.1 21 12.1 21Z" fill="var(--gold-badge)"/>
		<circle cx="13.8" cy="18.9" r="0.9" fill="#1E293B"/>`)

	fileIconRust = fileTypeIcon(`
		<circle cx="12" cy="12" r="7.2" stroke="var(--orange)" stroke-width="2.4" stroke-dasharray="3.2 2.4"/>
		<circle cx="12" cy="12" r="5" stroke="var(--orange)" stroke-width="1.8"/>
		<circle cx="12" cy="12" r="2" fill="var(--orange)"/>`)

	fileIconShell = fileTypeIcon(`
		<rect x="2.2" y="3.8" width="19.6" height="16.4" rx="3.2" fill="var(--teal-badge)"/>
		<path d="M6.8 9.2 10.4 12l-3.6 2.8M12.4 15.2h4.8" stroke="#FFFFFF" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconEnv = fileTypeIcon(`
		<circle cx="8.5" cy="12" r="4.5" stroke="var(--gold)" stroke-width="2.2"/>
		<circle cx="8.5" cy="12" r="1.3" fill="var(--gold)"/>
		<path d="M13 12h8M17.8 12v3M20.8 12v2.2" stroke="var(--gold)" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconConfig = fileTypeIcon(`
		<path d="M4 7h16M4 12h16M4 17h16" stroke="var(--violet)" stroke-width="2" stroke-linecap="round"/>
		<circle cx="9" cy="7" r="2.2" fill="var(--violet)"/>
		<circle cx="15.5" cy="12" r="2.2" fill="var(--violet)"/>
		<circle cx="10.5" cy="17" r="2.2" fill="var(--violet)"/>`)

	fileIconSQL = fileTypeIcon(`
		<ellipse cx="12" cy="6.2" rx="7.2" ry="3" stroke="var(--sky)" stroke-width="2"/>
		<path d="M4.8 6.2v11.6c0 1.6 3.2 3 7.2 3s7.2-1.4 7.2-3V6.2" stroke="var(--sky)" stroke-width="2"/>
		<path d="M4.8 12c0 1.6 3.2 3 7.2 3s7.2-1.4 7.2-3" stroke="var(--sky)" stroke-width="1.9"/>`)

	fileIconDocker = fileTypeIcon(`
		<rect x="4" y="10" width="3.4" height="3.2" rx="0.6" fill="var(--sky-detail)"/>
		<rect x="8.3" y="10" width="3.4" height="3.2" rx="0.6" fill="var(--sky-detail)"/>
		<rect x="12.6" y="10" width="3.4" height="3.2" rx="0.6" fill="var(--sky-detail)"/>
		<rect x="8.3" y="5.8" width="3.4" height="3.2" rx="0.6" fill="var(--sky-detail)"/>
		<rect x="12.6" y="5.8" width="3.4" height="3.2" rx="0.6" fill="var(--sky-detail)"/>
		<path d="M2.5 14.4h17.2c.8 0 1.5-.3 1.9-.9.5.9.1 2.7-1.5 3.9-1.7 1.3-4.2 2-7.4 2-5.4 0-9.6-2.2-10.2-5Z" fill="var(--sky)"/>`)

	fileIconGit = fileTypeIcon(`
		<circle cx="7" cy="6.5" r="2.4" stroke="var(--orange)" stroke-width="2.1"/>
		<circle cx="7" cy="17.5" r="2.4" stroke="var(--orange)" stroke-width="2.1"/>
		<circle cx="17" cy="11.5" r="2.4" stroke="var(--orange)" stroke-width="2.1"/>
		<path d="M7 9v6M14.6 11.5H10.5C8.5 11.5 7 10.5 7 8.9" stroke="var(--orange)" stroke-width="2.1" stroke-linecap="round"/>`)

	fileIconC = fileTypeIcon(`
		<polygon points="12,2.4 20.3,7.2 20.3,16.8 12,21.6 3.7,16.8 3.7,7.2" fill="var(--blue-badge)"/>
		<path d="M15.4 9.2A4.4 4.4 0 1 0 15.4 14.8" stroke="#FFFFFF" stroke-width="2.3" stroke-linecap="round"/>`)

	fileIconJava = fileTypeIcon(`
		<path d="M6 10.5h9.5v4.5a4.5 4.5 0 0 1-4.5 4.5H10.5A4.5 4.5 0 0 1 6 15v-4.5Z" stroke="var(--red)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M15.5 11.5H17a2.2 2.2 0 0 1 0 4.4h-1.5" stroke="var(--red)" stroke-width="2" stroke-linecap="round"/>
		<path d="M9.5 4.5c-.8 1 .8 2 0 3M13 4.5c-.8 1 .8 2 0 3" stroke="var(--red)" stroke-width="1.9" stroke-linecap="round"/>`)

	fileIconKotlin = fileTypeIcon(`
		<polygon points="3.5,3.5 20.5,3.5 12,12 20.5,20.5 3.5,20.5" fill="var(--violet)"/>
		<polygon points="3.5,3.5 13,3.5 3.5,13" fill="var(--red)"/>`)

	fileIconSwift = fileTypeIcon(`
		<rect x="2.2" y="2.2" width="19.6" height="19.6" rx="4.5" fill="var(--orange-badge)"/>
		<path d="M17.8 16.4c-.9.8-2.4 1.3-4.2 1.1-3-.3-5.7-2.2-7.4-4.7 2.2 1.2 4.4 1.6 6.1 1.1-2-1.5-3.9-3.6-5-5.8 1.9 1.3 4.1 2.5 5.9 3-1.2-1.6-2.3-3.4-2.8-5.1 2.7 1.8 5.2 4.3 6.2 7 .5 1.3.4 2.4 1.2 3.4Z" fill="#FFFFFF"/>`)

	fileIconRuby = fileTypeIcon(`
		<polygon points="6.5,4.2 17.5,4.2 21.5,9.5 12,20.2 2.5,9.5" fill="var(--red-badge)"/>
		<polyline points="2.5,9.5 21.5,9.5" stroke="#FCA5A5" stroke-width="1.4"/>
		<polyline points="8.5,4.2 12,9.5 15.5,4.2" stroke="#FCA5A5" stroke-width="1.4" stroke-linejoin="round"/>`)

	fileIconPHP = fileTypeIcon(`
		<ellipse cx="12" cy="12" rx="10" ry="6.8" fill="var(--violet-badge)"/>
		<path d="M7.5 14.8V9.2h2.2a1.7 1.7 0 0 1 0 3.4H7.5M14.5 14.8V9.2h2.2a1.7 1.7 0 0 1 0 3.4h-2.2" stroke="#FFFFFF" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconGraphQL = fileTypeIcon(`
		<polygon points="12,3.2 19.6,7.6 19.6,16.4 12,20.8 4.4,16.4 4.4,7.6" stroke="var(--pink)" stroke-width="1.8" stroke-linejoin="round"/>
		<polygon points="12,3.2 19.6,16.4 4.4,16.4" stroke="var(--pink)" stroke-width="1.6" stroke-linejoin="round"/>
		<circle cx="12" cy="3.2" r="1.6" fill="var(--pink)"/>
		<circle cx="19.6" cy="7.6" r="1.6" fill="var(--pink)"/>
		<circle cx="19.6" cy="16.4" r="1.6" fill="var(--pink)"/>
		<circle cx="12" cy="20.8" r="1.6" fill="var(--pink)"/>
		<circle cx="4.4" cy="16.4" r="1.6" fill="var(--pink)"/>
		<circle cx="4.4" cy="7.6" r="1.6" fill="var(--pink)"/>`)

	fileIconImage = fileTypeIcon(`
		<rect x="2.8" y="3.8" width="18.4" height="16.4" rx="2.8" stroke="var(--teal)" stroke-width="2"/>
		<circle cx="8.5" cy="9" r="1.8" fill="var(--teal)"/>
		<path d="M3.8 17.8 9.2 12.6l3.4 3.2 2.8-2.6 4.8 4.6" stroke="var(--teal)" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>`)

	fileIconSVG = fileTypeIcon(`
		<path d="M5 17.5C5 10 10.5 6.5 19 6.5" stroke="var(--gold)" stroke-width="2.1" stroke-linecap="round"/>
		<circle cx="5" cy="17.5" r="2.2" fill="var(--gold)"/>
		<circle cx="19" cy="6.5" r="2.2" fill="var(--gold)"/>
		<rect x="10.2" y="10.2" width="3.8" height="3.8" rx="0.8" fill="var(--orange)"/>`)

	fileIconPDF = fileTypeIcon(`
		<path d="M6 2.8h8.2L19.2 7.8v13.4a1.2 1.2 0 0 1-1.2 1.2H6a1.2 1.2 0 0 1-1.2-1.2V4A1.2 1.2 0 0 1 6 2.8Z" stroke="var(--red)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5.2" stroke="var(--red)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M8.5 14.5h7M8.5 17.5h4.5" stroke="var(--red)" stroke-width="2" stroke-linecap="round"/>`)

	fileIconSheet = fileTypeIcon(`
		<path d="M6 2.8h8.2L19.2 7.8v13.4a1.2 1.2 0 0 1-1.2 1.2H6a1.2 1.2 0 0 1-1.2-1.2V4A1.2 1.2 0 0 1 6 2.8Z" stroke="var(--green)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5.2" stroke="var(--green)" stroke-width="2" stroke-linejoin="round"/>
		<rect x="7.8" y="11.2" width="8.4" height="7.4" rx="1" stroke="var(--green)" stroke-width="1.6"/>
		<path d="M7.8 14.9h8.4M12 11.2v7.4" stroke="var(--green)" stroke-width="1.5"/>`)

	fileIconDoc = fileTypeIcon(`
		<path d="M6 2.8h8.2L19.2 7.8v13.4a1.2 1.2 0 0 1-1.2 1.2H6a1.2 1.2 0 0 1-1.2-1.2V4A1.2 1.2 0 0 1 6 2.8Z" stroke="var(--blue)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5.2" stroke="var(--blue)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M8.4 12.2h7.2M8.4 15.2h7.2M8.4 18.2h4.6" stroke="var(--blue)" stroke-width="1.8" stroke-linecap="round"/>`)

	fileIconSlide = fileTypeIcon(`
		<rect x="3" y="4.5" width="18" height="12.5" rx="2.2" stroke="var(--orange)" stroke-width="2"/>
		<path d="M8.2 13.5v-3M12 13.5v-5M15.8 13.5v-2" stroke="var(--orange)" stroke-width="2" stroke-linecap="round"/>
		<path d="M12 17v3.2M8.5 20.2h7" stroke="var(--orange)" stroke-width="1.9" stroke-linecap="round"/>`)

	fileIconLock = fileTypeIcon(`
		<rect x="4.5" y="10.5" width="15" height="10.2" rx="2.4" stroke="var(--slate)" stroke-width="2.1"/>
		<path d="M8 10.5V7.8a4 4 0 0 1 8 0v2.7" stroke="var(--slate)" stroke-width="2.1" stroke-linecap="round"/>
		<circle cx="12" cy="15.6" r="1.4" fill="var(--slate)"/>`)

	fileIconFolder = fileTypeIcon(`
		<path d="M2.5 6.2A2.2 2.2 0 0 1 4.7 4h4.7c.7 0 1.3.3 1.7.9l1.1 1.4h7.1a2.2 2.2 0 0 1 2.2 2.2v1.8H2.5V6.2Z" fill="var(--folder-tab)"/>
		<path d="M2.5 9.2h19v8.6A2.2 2.2 0 0 1 19.3 20H4.7a2.2 2.2 0 0 1-2.2-2.2V9.2Z" fill="var(--folder-face)"/>`)

	fileIconGeneric = fileTypeIcon(`
		<path d="M6.2 2.8h7.8L19 7.8v13.2a1.2 1.2 0 0 1-1.2 1.2H6.2A1.2 1.2 0 0 1 5 21V4a1.2 1.2 0 0 1 1.2-1.2Z" stroke="var(--slate)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5" stroke="var(--slate)" stroke-width="2" stroke-linejoin="round"/>
		<path d="M8.5 12.8h7M8.5 16.3h5" stroke="var(--slate-detail)" stroke-width="1.8" stroke-linecap="round"/>`)
)

var (
	fileLineSuffixRe = regexp.MustCompile(`:(\d+)(?::\d+)?$`)
	hashLineRe       = regexp.MustCompile(`^L?(\d+)(?:-L?\d+)?$`)
)

type parsedFileLink struct {
	Path string // normalized file path (absolute or relative)
	Line int    // optional 1-based line number (0 if none)
}

// parseFileLinkDest parses a Markdown link destination into a local file path.
// Web URLs (http/https/mailto/conversation), empty strings, and bare #anchors
// return ok=false so only real file references receive file-type icons.
func parseFileLinkDest(dest string) (parsedFileLink, bool) {
	raw := strings.TrimSpace(dest)
	if raw == "" || strings.HasPrefix(raw, "#") {
		return parsedFileLink{}, false
	}
	lower := strings.ToLower(raw)
	for _, scheme := range []string{"http://", "https://", "mailto:", "tel:", "data:", "javascript:", "conversation://"} {
		if strings.HasPrefix(lower, scheme) {
			return parsedFileLink{}, false
		}
	}

	var p string
	var line int
	if strings.HasPrefix(lower, "file://") {
		u, err := url.Parse(raw)
		if err != nil {
			return parsedFileLink{}, false
		}
		p = u.Path
		if u.Host != "" && !strings.EqualFold(u.Host, "localhost") {
			p = "//" + u.Host + p
		}
		if frag := strings.TrimSpace(u.Fragment); frag != "" {
			if m := hashLineRe.FindStringSubmatch(frag); len(m) == 2 {
				if n, err := strconv.Atoi(m[1]); err == nil {
					line = n
				}
			}
		}
	} else {
		// Reject other unknown URI schemes (e.g. "vscode://", "slack://") except Windows drive letters (`C:\...`).
		if idx := strings.Index(raw, "://"); idx > 0 {
			return parsedFileLink{}, false
		}
		p = raw
		if idx := strings.IndexByte(p, '#'); idx >= 0 {
			frag := strings.TrimSpace(p[idx+1:])
			p = p[:idx]
			if m := hashLineRe.FindStringSubmatch(frag); len(m) == 2 {
				if n, err := strconv.Atoi(m[1]); err == nil {
					line = n
				}
			}
		}
		if idx := strings.IndexByte(p, '?'); idx >= 0 {
			p = p[:idx]
		}
		if unesc, err := url.PathUnescape(p); err == nil {
			p = unesc
		}
	}

	if m := fileLineSuffixRe.FindStringSubmatchIndex(p); m != nil {
		if n, err := strconv.Atoi(p[m[2]:m[3]]); err == nil && line == 0 {
			line = n
		}
		p = p[:m[0]]
	}
	p = strings.TrimSpace(p)
	// Both file URLs and bare Markdown destinations can prefix a drive path with a slash.
	if runtime.GOOS == "windows" && strings.HasPrefix(p, "/") && isWindowsAbsPath(p[1:]) {
		p = p[1:]
	}
	if p == "" || strings.ContainsRune(p, 0) || strings.HasSuffix(p, "/") || strings.HasSuffix(p, `\`) {
		return parsedFileLink{}, false
	}

	// Accept absolute paths, relative paths with slashes, dotfiles, or known filenames/extensions.
	base := path.Base(strings.ReplaceAll(p, `\`, `/`))
	if base == "" || base == "." || base == ".." {
		return parsedFileLink{}, false
	}
	hasSlash := strings.ContainsAny(p, `/\`)
	hasDot := strings.Contains(base, ".")
	if !hasSlash && !hasDot && !isKnownSpecialFilename(base) {
		return parsedFileLink{}, false
	}
	return parsedFileLink{Path: p, Line: line}, true
}

func isKnownSpecialFilename(base string) bool {
	switch strings.ToLower(base) {
	case "dockerfile", "makefile", "justfile", "procfile", "gemfile", "rakefile", "vagrantfile", "license", "readme", "changelog":
		return true
	}
	return false
}

// fileIconForPath selects a crisp full-color vector file-type SVG for a file path or filename.
func fileIconForPath(filePath string) *ui.SVG {
	clean := strings.ReplaceAll(strings.TrimSpace(filePath), `\`, `/`)
	base := strings.ToLower(path.Base(clean))
	if base == "" || base == "." {
		return fileIconGeneric
	}

	// Exact special filenames and dotfiles first
	switch {
	case base == "dockerfile" || strings.HasPrefix(base, "dockerfile.") || base == ".dockerignore" || strings.HasPrefix(base, "docker-compose."):
		return fileIconDocker
	case base == ".gitignore" || base == ".gitattributes" || base == ".gitmodules":
		return fileIconGit
	case base == ".env" || strings.HasPrefix(base, ".env."):
		return fileIconEnv
	case base == "go.mod":
		return fileIconGo
	case base == "go.sum" || base == "package-lock.json" || base == "pnpm-lock.yaml" || base == "yarn.lock" || base == "cargo.lock" || strings.HasSuffix(base, ".lock"):
		return fileIconLock
	case base == "cargo.toml":
		return fileIconRust
	case base == "makefile" || base == "justfile":
		return fileIconShell
	}

	ext := strings.ToLower(path.Ext(base))
	switch ext {
	case ".go":
		return fileIconGo
	case ".ts", ".mts", ".cts":
		return fileIconTS
	case ".tsx":
		return fileIconTSX
	case ".js", ".mjs", ".cjs":
		return fileIconJS
	case ".jsx":
		return fileIconJSX
	case ".vue":
		return fileIconVue
	case ".svelte":
		return fileIconSvelte
	case ".html", ".htm", ".xhtml", ".xml", ".plist":
		return fileIconHTML
	case ".css":
		return fileIconCSS
	case ".scss", ".sass", ".less", ".styl":
		return fileIconSCSS
	case ".json", ".jsonc", ".json5":
		return fileIconJSON
	case ".md", ".mdx", ".markdown":
		return fileIconMarkdown
	case ".py", ".pyi", ".ipynb":
		return fileIconPython
	case ".rs":
		return fileIconRust
	case ".sh", ".bash", ".zsh", ".fish", ".ps1", ".bat", ".cmd":
		return fileIconShell
	case ".yml", ".yaml", ".toml", ".ini", ".conf", ".cfg", ".properties", ".editorconfig":
		return fileIconConfig
	case ".sql", ".sqlite", ".sqlite3", ".db", ".prisma":
		return fileIconSQL
	case ".c", ".h", ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".cs":
		return fileIconC
	case ".java":
		return fileIconJava
	case ".kt", ".kts":
		return fileIconKotlin
	case ".swift":
		return fileIconSwift
	case ".rb":
		return fileIconRuby
	case ".php":
		return fileIconPHP
	case ".graphql", ".gql":
		return fileIconGraphQL
	case ".svg", ".mmd", ".mermaid":
		return fileIconSVG
	case ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".avif", ".bmp":
		return fileIconImage
	case ".pdf":
		return fileIconPDF
	case ".xlsx", ".xls", ".xlsm", ".xlsb", ".csv", ".tsv", ".ods", ".numbers":
		return fileIconSheet
	case ".docx", ".doc", ".rtf", ".odt", ".pages":
		return fileIconDoc
	case ".pptx", ".ppt", ".odp", ".key":
		return fileIconSlide
	default:
		return fileIconGeneric
	}
}

// isBinaryFileFormat identifies formats that the text editor should not read.
func isBinaryFileFormat(filePath string) bool {
	ext := strings.ToLower(path.Ext(strings.ReplaceAll(strings.TrimSpace(filePath), `\`, `/`)))
	switch ext {
	case ".xlsx", ".xls", ".xlsm", ".xlsb", ".ods", ".numbers",
		".docx", ".doc", ".docm", ".rtf", ".odt", ".pages",
		".pptx", ".ppt", ".pptm", ".pps", ".ppsx", ".odp", ".key",
		".pdf",
		".zip", ".tar", ".gz", ".tgz", ".bz2", ".xz", ".7z", ".rar", ".dmg", ".pkg",
		".mp4", ".mov", ".webm", ".mkv", ".avi", ".m4v", ".mp3", ".wav", ".m4a", ".aac", ".flac", ".ogg", ".opus",
		".tiff", ".tif", ".heic", ".heif", ".avif", ".psd":
		return true
	}
	return false
}

// fileIconView renders a full-color file-type icon element for lists, tool rows, and file headers.
func fileIconView(filePath string, size float32) ui.Element {
	svg := fileIconForPath(filePath)
	return ui.Image(svg).Fit(ui.Contain).Style(style.Width(size), style.Height(size), style.NoShrink(true))
}

// folderIconView renders a crisp filled two-tone folder icon for workspace trees.
func folderIconView(size float32) ui.Element {
	return ui.Image(fileIconFolder).Fit(ui.Contain).Style(style.Width(size), style.Height(size), style.NoShrink(true))
}

// fileLinkInlineIcon implements mmd.Options.LinkIcon, drawing a crisp baseline-aligned
// colored file-type icon immediately before every local file link in Markdown.
func fileLinkInlineIcon(dest string, size float32) (mmd.InlineObject, bool) {
	parsed, ok := parseFileLinkDest(dest)
	if !ok {
		return mmd.InlineObject{}, false
	}
	svg := fileIconForPath(parsed.Path)
	iconSize := size * 0.96
	gap := size * 0.28
	return mmd.InlineObject{
		Width:  iconSize + gap,
		Height: iconSize * 0.80,
		Depth:  iconSize * 0.20,
		Draw: func(p *ui.Painter, r ui.Rect) {
			box := ui.Rect{X: r.X, Y: r.Y, W: iconSize, H: iconSize}
			p.Image(svg, box, ui.Contain)
		},
	}, true
}

func resolveFilePathForThread(filePath, worktree string) (absPath string, relPath string, inWorktree bool) {
	cleaned := filepath.Clean(filePath)
	wt := strings.TrimSpace(worktree)
	if wt != "" {
		wtClean := filepath.Clean(wt)
		if filepath.IsAbs(cleaned) {
			absPath = cleaned
		} else {
			absPath = filepath.Join(wtClean, cleaned)
		}
		if rel, err := filepath.Rel(wtClean, absPath); err == nil && rel != "" && rel != "." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && rel != ".." {
			return absPath, filepath.ToSlash(rel), true
		}
		return absPath, "", false
	}
	return cleaned, "", false
}

func (s *desktop) openMarkdownLink(t domain.Thread, dest string) {
	s.openMarkdownLinkFrom(t, t.Worktree, dest)
}

func (s *desktop) openMarkdownLinkFrom(t domain.Thread, base, dest string) {
	raw := strings.TrimSpace(dest)
	if raw == "" {
		return
	}
	lower := strings.ToLower(raw)
	if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "mailto:") {
		s.openFolderInOS(raw)
		return
	}
	parsed, ok := parseFileLinkDest(raw)
	if !ok {
		return
	}
	absPath, _, _ := resolveFilePathForThread(parsed.Path, base)
	if !filepath.IsAbs(absPath) {
		s.pushErrorToast(s.tr("Could not open file"))
		return
	}
	_, relPath, inWT := resolveFilePathForThread(absPath, t.Worktree)
	if isLocalWebDocument(absPath) {
		root := filepath.Dir(absPath)
		if inWT {
			root = t.Worktree
		}
		fragment := ""
		if _, value, ok := strings.Cut(raw, "#"); ok {
			fragment, _ = url.PathUnescape(value)
		}
		threadID := t.ID
		if current, found := s.workspaceTarget(s.current()); found {
			threadID = current.ID
		}
		s.openLocalWebDocument(threadID, absPath, root, fragment)
		return
	}
	if isPreviewableImagePath(absPath) {
		s.openImageFile(absPath, "")
		return
	}
	if t.ID == "" {
		s.pushErrorToast(s.tr("Could not open file"))
		return
	}
	name := absPath
	if inWT && !isBinaryFileFormat(absPath) {
		name = relPath
	}
	open := func() {
		s.prefs.ShowWorkspace = true
		s.openWorkspacePage(wsPageFiles)
		s.openFileEditor(t.ID, name)
	}
	if pv := s.panel(t.ID); pv.edit != nil && pv.edit.Buffer.Modified() {
		s.ask(s.tr("Discard unsaved edits?"), open)
	} else {
		open()
	}
}

func (s *desktop) openFileWithDefaultApp(filename string) {
	if s.win != nil {
		go func() {
			if err := mygo.Shell.OpenPath(filename); err != nil {
				s.post(func() {
					s.pushErrorToast(fmt.Sprintf("%s: %v", s.tr("Could not open file"), err))
				})
			}
		}()
		return
	}
	if err := mygo.Shell.OpenPath(filename); err != nil {
		s.pushErrorToast(fmt.Sprintf("%s: %v", s.tr("Could not open file"), err))
	}
}

func (s *desktop) revealFileInOS(filePath string) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return
	}
	go func() {
		var cmd *exec.Cmd
		switch runtime.GOOS {
		case "darwin":
			cmd = exec.Command("open", "-R", p)
		case "windows":
			cmd = exec.Command("explorer", "/select,"+p)
		default:
			cmd = exec.Command("xdg-open", filepath.Dir(p))
		}
		_ = cmd.Run()
	}()
}

// streamPacer smooths bursty or ultra-fast LLM output into a steady 60fps liquid flow
// so fast models (200–1000+ tok/s) still show a visible, FlowDown-style multi-line ink
// fade wave instead of slamming entire paragraphs onto screen in one frame.
type streamPacer struct {
	initialized bool
	liveSeen    bool
	pacingPrev  bool
	shown       int
	carry       float64
	smoothRate  float64
	lastAt      time.Time
	limitSource string
	limit       int
}

func (sp *streamPacer) safeEnd(src string) int {
	if sp.limitSource != src {
		sp.limitSource = src
		sp.limit = safeMarkdownStreamEnd(src, true)
	}
	return sp.limit
}

func (sp *streamPacer) step(now time.Time, src string, active, reduceMotion bool) (string, bool) {
	shown, pacing, _ := sp.stepWithOpts(now, src, active, reduceMotion, false)
	return shown, pacing
}

func (sp *streamPacer) stepWithOpts(now time.Time, src string, active, reduceMotion, snapNow bool) (string, bool, bool) {
	if !active || reduceMotion {
		sp.limitSource, sp.limit = "", 0
	}
	if reduceMotion {
		sp.initialized = true
		sp.pacingPrev = false
		sp.shown = len(src)
		sp.carry = 0
		sp.smoothRate = 0
		sp.lastAt = now
		return src, false, false
	}
	if !sp.initialized {
		sp.initialized = true
		if !active {
			// Historical message loaded already complete: render immediately at 0 FPS.
			sp.shown = len(src)
			sp.pacingPrev = false
			sp.smoothRate = 0
			sp.lastAt = now
			return src, false, false
		}
		sp.liveSeen = true
		if snapNow {
			// Active message first rendered when resuming from background/hidden:
			// show already-accumulated text immediately with zero catch-up replay,
			// while keeping liveSeen=true so subsequent live chunks still glide smoothly.
			limit := sp.safeEnd(src)
			sp.shown = limit
			sp.carry = 0
			sp.smoothRate = 0
			sp.lastAt = now
			return src[:sp.shown], false, true
		}
		sp.shown = 0
		sp.pacingPrev = false
		sp.smoothRate = 0
		sp.lastAt = now
	}
	if active {
		sp.liveSeen = true
	}
	if !sp.liveSeen {
		sp.shown = len(src)
		sp.pacingPrev = false
		sp.smoothRate = 0
		sp.lastAt = now
		return src, false, false
	}
	if sp.shown > len(src) {
		sp.shown = len(src)
	}
	limit := len(src)
	if active {
		limit = sp.safeEnd(src)
		if limit < sp.shown {
			limit = sp.shown
		}
	}
	if sp.shown >= limit {
		sp.lastAt = now
		sp.carry = 0
		sp.smoothRate = 0
		sp.pacingPrev = false
		return src[:sp.shown], false, false
	}

	dt := now.Sub(sp.lastAt)
	if snapNow || (sp.pacingPrev && !sp.lastAt.IsZero() && dt >= backgroundFrameStallThreshold) {
		// Resuming from hidden/minimized or waking from a throttled background stall
		// (e.g. Windows DWM 1-FPS DXGI wait): snap cleanly to the current text instead
		// of replaying accumulated backlog as a sudden fast typing burst.
		sp.shown = limit
		sp.carry = 0
		sp.smoothRate = 0
		sp.lastAt = now
		sp.pacingPrev = false
		return src[:sp.shown], false, true
	}
	if sp.lastAt.IsZero() || dt <= 0 {
		dt = 16 * time.Millisecond
	} else if !sp.pacingPrev && dt > 50*time.Millisecond {
		// Pacer was caught up waiting for the next network token in foreground:
		// treat the newly arrived chunk as starting at a normal 16ms frame step.
		dt = 16 * time.Millisecond
		sp.smoothRate = 0
	} else if dt > 350*time.Millisecond {
		dt = 350 * time.Millisecond
	}
	sp.lastAt = now

	backlog := limit - sp.shown
	// Balance English (1 byte/char) vs CJK (3 bytes/char) visual reading pace by
	// sampling the upcoming slice so English thinking/prose glides smoothly instead
	// of dumping whole sentences 3x faster than Chinese.
	sampleEnd := min(sp.shown+64, limit)
	nonASCII := 0
	for i := sp.shown; i < sampleEnd; i++ {
		if src[i] >= 0x80 {
			nonASCII++
		}
	}
	byteScale := 0.62
	if sampleLen := sampleEnd - sp.shown; sampleLen > 0 {
		byteScale = 0.62 + 0.38*(float64(nonASCII)/float64(sampleLen))
	}
	baseRate := 185.0 * byteScale
	softCap := 660.0 * byteScale
	maxCap := 1350.0 * byteScale

	// Anti-burst liquid velocity curve with EMA smoothing so chunks ease smoothly
	// up to speed and taper gently at the end instead of lurching between bursts.
	targetRate := baseRate + float64(backlog)*0.52
	if targetRate > softCap {
		if backlog > 1200 {
			targetRate = min(softCap+float64(backlog-1200)*0.45*byteScale, maxCap)
		} else {
			targetRate = softCap
		}
	}
	if sp.smoothRate <= 0 {
		// Gentle attack on first frame of a new burst so initial words float in softly.
		sp.smoothRate = min(targetRate, baseRate*1.25)
	} else {
		alpha := 1 - math.Exp(-dt.Seconds()/0.09)
		sp.smoothRate += (targetRate - sp.smoothRate) * alpha
	}
	rate := sp.smoothRate
	sp.carry += rate * dt.Seconds()
	adv := int(sp.carry)
	if adv < 1 {
		sp.pacingPrev = true
		return src[:sp.shown], true, false
	}

	next := min(sp.shown+adv, limit)
	next, visCost := snapMarkdownStreamBoundary(src, sp.shown, next, limit)
	sp.carry -= float64(visCost)
	if sp.carry < -24 {
		sp.carry = -24
	}
	sp.shown = next
	pacing := sp.shown < limit
	sp.pacingPrev = pacing
	return src[:sp.shown], pacing, false
}

// snapStreamBoundary advances i to a clean UTF-8 rune boundary, snapping short Latin
// words to word end so English prose never wraps mid-word while CJK flows char-by-char.
func snapStreamBoundary(src string, i, limit int) int {
	for i < limit && !utf8.RuneStart(src[i]) {
		i++
	}
	if i >= limit || i == 0 {
		return min(i, limit)
	}
	r, _ := utf8.DecodeRuneInString(src[i:])
	if isStreamASCIIWordByte(r) {
		end := i
		for end < limit && end-i < 12 {
			nr, sz := utf8.DecodeRuneInString(src[end:])
			if !isStreamASCIIWordByte(nr) {
				break
			}
			end += sz
		}
		if end < limit && end-i < 12 {
			return end
		}
	}
	return i
}

func isStreamASCIIWordByte(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_'
}

type chatMarkdownViewState struct {
	opts        mmd.Options
	dark        bool
	spring      bool
	muted       bool
	fontSize    float32
	lineH       float32
	uiFont      string
	codeFont    string
	textClarity float32
	set         bool
	source      string
	normalized  string
	sourceDark  bool
	hasImages   bool
	large       bool
	viewport    markdownBlockViewport
	codeBlocks  map[int]*markdownCodeState
	details     []mdDetailSegment
	hasDetails  bool
	sourceReady bool
}

// chatMarkdownStreamState persists across ui.List virtualization unmounts and remounts
// so scrolling up and back down never replays streamPacer or ink-fade animations on text
// the user has already seen.
type chatMarkdownStreamState struct {
	pacer       streamPacer
	shownBefore int
	revealSnap  mmd.RevealSnapshot
	activeView  *mmd.ViewElement
	mounted     bool
	snap        bool
}

func (s *desktop) markdownStreamState(threadID, key string) *chatMarkdownStreamState {
	if s.mdStreamStates == nil {
		s.mdStreamStates = make(map[string]*chatMarkdownStreamState, 64)
	}
	fullKey := threadID + "\x00" + key
	if st, ok := s.mdStreamStates[fullKey]; ok {
		return st
	}
	if len(s.mdStreamStates) > 2048 {
		// Mounted renderers still own their restoration state.
		for k, v := range s.mdStreamStates {
			if !v.mounted {
				delete(s.mdStreamStates, k)
				if len(s.mdStreamStates) <= 1024 {
					break
				}
			}
		}
	}
	st := &chatMarkdownStreamState{}
	s.mdStreamStates[fullKey] = st
	return st
}

var (
	chatMDRevealedMu sync.RWMutex
	chatMDRevealed   = map[ui.Element]func() bool{}
)

func registerChatMDRevealed(el ui.Element, fn func() bool) {
	chatMDRevealedMu.Lock()
	chatMDRevealed[el] = fn
	chatMDRevealedMu.Unlock()
	ui.OnCleanup(func() {
		chatMDRevealedMu.Lock()
		delete(chatMDRevealed, el)
		chatMDRevealedMu.Unlock()
	})
}

// chatMarkdownRevealed reports whether a chatMarkdown element has finished both
// rate-smoothed pacing and per-span ink fade-in.
func chatMarkdownRevealed(el ui.Element) bool {
	chatMDRevealedMu.RLock()
	fn := chatMDRevealed[el]
	chatMDRevealedMu.RUnlock()
	if fn == nil {
		return true
	}
	return fn()
}

func chatMarkdownTheme(tk *ltheme.Tokens, fontSize, lineHeight float32) *mmd.Theme {
	return chatMarkdownThemeForClarity(tk, false, false, fontSize, lineHeight, defaultUIFont, defaultCodeFont, 0)
}

func chatMarkdownThemeFor(tk *ltheme.Tokens, spring, muted bool, fontSize, lineHeight float32, uiFont, codeFont string) *mmd.Theme {
	return chatMarkdownThemeForClarity(tk, spring, muted, fontSize, lineHeight, uiFont, codeFont, 0)
}

func chatMarkdownThemeForClarity(tk *ltheme.Tokens, spring, muted bool, fontSize, lineHeight float32, uiFont, codeFont string, textClarity float32) *mmd.Theme {
	if fontSize <= 0 {
		fontSize = defaultChatFontSize
	}
	if lineHeight <= 0 {
		lineHeight = 1.64
	}
	if uiFont == "" {
		uiFont = defaultUIFont
	}
	if codeFont == "" {
		codeFont = defaultCodeFont
	}
	textFg := tk.Text
	strongFg := tk.Text
	strongWeight := 600
	blockSpacing := float32(0.55)
	itemSpacing := float32(0.35)
	codeFg := tk.Text
	codeBg := tk.FillSecondary
	if spring && !tk.Dark {
		codeFg = style.Hex("#117A6D")
		codeBg = style.RGBA(36, 179, 162, 0.095)
	}
	if muted {
		// Calm editorial narration tone for reasoning/thinking blocks: stays clearly
		// legible on warm ivory porcelain and dark slate without competing against main prose.
		textFg = tk.TextSecondary
		strongFg = tk.TextSecondary
		strongWeight = 520
		blockSpacing = 0.36
		itemSpacing = 0.28
		if spring && !tk.Dark {
			textFg = tk.TextTertiary
			codeFg = style.Hex("#4B6463")
			codeBg = style.RGBA(36, 179, 162, 0.065)
		} else if spring && tk.Dark {
			textFg = tk.TextTertiary
			codeFg = style.Hex("#84C6BD")
			codeBg = style.RGBA(79, 226, 205, 0.08)
		} else {
			codeFg = tk.TextSecondary
			codeBg = tk.FillQuaternary
		}
	}
	mutedFg := tk.TextSecondary
	quoteTextFg := tk.TextSecondary
	headingBaseFg := tk.Text
	linkFg := tk.InfoText
	quoteBarCol := tk.Border
	ruleCol := tk.Border
	if k := wallpaperTextContrastFactor(textClarity); k > 0 {
		primaryInk, mutedInk, subtleInk := wallpaperTextInkTargets(spring, tk.Dark)
		if muted {
			// Deepen (Light) or brighten (Dark) muted thinking/reasoning narration ink cleanly
			// with zero backing plates or chunky weights, keeping calm visual hierarchy.
			textFg = textFg.Mix(subtleInk, k*0.94)
			strongFg = strongFg.Mix(mutedInk, k*0.96)
			codeFg = codeFg.Mix(mutedInk, k*0.72)
		} else {
			textFg = textFg.Mix(primaryInk, k)
			strongFg = strongFg.Mix(primaryInk, k)
			if spring && !tk.Dark {
				codeFg = codeFg.Mix(style.Hex("#043D36"), k*0.75)
				codeBg = style.RGBA(36, 179, 162, 0.095+0.055*k)
			} else {
				codeFg = codeFg.Mix(primaryInk, k*0.70)
			}
		}
		linkFg = linkFg.Mix(primaryInk, k*0.36)
		mutedFg = mutedFg.Mix(mutedInk, k*0.94)
		quoteTextFg = quoteTextFg.Mix(mutedInk, k*0.94)
		headingBaseFg = headingBaseFg.Mix(primaryInk, k)
		quoteBarCol = quoteBarCol.Mix(subtleInk, k*0.60)
		ruleCol = ruleCol.Mix(subtleInk, k*0.48)
	}
	th := &mmd.Theme{
		FontSize:         fontSize,
		Font:             uiFont,
		CodeFont:         codeFont,
		LineHeight:       lineHeight,
		Text:             textFg,
		Muted:            mutedFg,
		Link:             linkFg,
		Strong:           strongFg,
		StrongWeight:     style.Weight(strongWeight),
		Code:             codeFg,
		CodeBackground:   codeBg,
		CodeSize:         0.875,
		BlockSpacing:     blockSpacing,
		ItemSpacing:      itemSpacing,
		QuoteBar:         quoteBarCol,
		QuoteText:        quoteTextFg,
		QuoteBarWidth:    3,
		Alerts:           [5]style.Color{tk.Info, tk.Success, tk.Purple, tk.Warning, tk.Error},
		Rule:             ruleCol,
		TableBorder:      tk.BorderSecondary,
		TableHeader:      tk.FillQuaternary,
		TableCellPadding: [2]float32{1, 0.75},
		Checkbox:         tk.Primary,
	}
	// Harmonious ChatGPT-style heading hierarchy: crisp semibold weights that stay clean
	// across macOS SF Pro / PingFang SC and Windows Segoe UI / Microsoft YaHei UI.
	headingSizes := [6]float32{1.35, 1.22, 1.11, 1.05, 1.0, 1.0}
	headingTop := [6]float32{0.95, 0.85, 0.72, 0.62, 0.55, 0.55}
	headingBot := [6]float32{0.45, 0.40, 0.34, 0.30, 0.28, 0.28}
	for i := range th.Headings {
		if muted {
			size := 1 + (headingSizes[i]-1)*0.25
			th.Headings[i] = mmd.HeadingStyle{Size: size, Weight: 550, Color: strongFg, Top: 0.35, Bottom: 0.25}
			continue
		}
		w := 620
		if i == 0 {
			w = 650
		}
		th.Headings[i] = mmd.HeadingStyle{Size: headingSizes[i], Weight: style.Weight(w), Color: headingBaseFg, Top: headingTop[i], Bottom: headingBot[i]}
	}
	return th
}

type cachedCodeSpans struct {
	src, lang string
	dark      bool
	spans     []ui.Span
}

// renderSyntaxCode renders syntax-highlighted code with an explicit configurable monospace font
// (bypassing lobe-mygo/pkg/code's internal hardcoded Font("monospace")).
func renderSyntaxCode(key, src, lang, fontFamily string, fontSize, lineHeight float32, wrap bool, padV, padH float32) ui.Element {
	return renderSyntaxCodeReactive(key, func() string { return src }, lang, func() string { return fontFamily }, fontSize, lineHeight, wrap, padV, padH)
}

func renderSyntaxCodeReactive(key string, srcFn func() string, lang string, fontFamilyFn func() string, fontSize, lineHeight float32, wrap bool, padV, padH float32) ui.Element {
	if fontSize <= 0 {
		fontSize = 12
	}
	if lineHeight <= 0 {
		lineHeight = 1.58
	}
	var outer ui.Element
	if wrap {
		outer = ui.Column().Key(key)
	} else {
		outer = ui.ScrollView().Style(style.Direction(style.Horizontal), style.Overflow(style.ScrollX)).Key(key)
	}
	outer.Direction(ui.LeftToRight).Style(
		style.AlignSelf(style.Stretch),
		style.Font(func() string {
			if f := fontFamilyFn(); f != "" {
				return f
			}
			return defaultCodeFont
		}),
		style.FontSize(fontSize),
		style.LineHeight(lineHeight),
		style.TabSize(4),
	)
	var hl cachedCodeSpans
	spansFn := func() []ui.Span {
		tk := ltheme.TokensOf()
		trimmed := strings.TrimRight(strings.TrimLeft(srcFn(), "\r\n"), " \t\r\n")
		if hl.src != trimmed || hl.lang != lang || hl.dark != tk.Dark {
			hl = cachedCodeSpans{
				src:   trimmed,
				lang:  lang,
				dark:  tk.Dark,
				spans: code.Spans(code.Theme(tk), lang, trimmed),
			}
		}
		return hl.spans
	}
	outer.Children(func() {
		padBottom := padV
		if !wrap && padV > 0 {
			padBottom = max(padV, scrollbarGutter)
		}
		innerAttrs := []style.Attr{style.Padding(padV, padH, padBottom, padH)}
		if !wrap {
			innerAttrs = append(innerAttrs, style.Shrink(0))
		}
		ui.Column().Style(innerAttrs...).Children(func() {
			rt := ui.Spans(spansFn)
			if !wrap {
				rt.Style(style.NoWrap(true))
			}
		})
	})
	return outer
}

// chatMarkdown renders Markdown with Lobe's chat typography, syntax-highlighted code blocks,
// colored inline file-type icons on file links, click-to-open in Workspace,
// and right-click file actions.
func (s *desktop) chatMarkdown(t domain.Thread, key, src string, p lmarkdown.MarkdownProps) ui.Element {
	return s.chatMarkdownWith(t, key, src, p, false, t.Worktree)
}

// chatMarkdownNarration renders muted editorial Markdown for reasoning/thinking narration,
// keeping bold summaries calm and whisper-light beneath primary assistant prose.
func (s *desktop) chatMarkdownNarration(t domain.Thread, key, src string, p lmarkdown.MarkdownProps) ui.Element {
	return s.chatMarkdownWith(t, key, src, p, true, t.Worktree)
}

func (s *desktop) chatMarkdownWith(t domain.Thread, key, src string, p lmarkdown.MarkdownProps, muted bool, linkBase string) ui.Element {
	return s.chatMarkdownCore(t, key, func() string { return src }, func() bool { return !p.Animated }, p.Animated, p, muted, linkBase)
}

// chatMarkdownStream renders a fine-grained reactive streaming Markdown entry driven
// directly by per-entry text/done signals via mmd.Stream so incoming text deltas update
// ONLY the active streaming paragraph with zero full-timeline rebuild.
func (s *desktop) chatMarkdownStream(t domain.Thread, key string, textSig *ui.Signal[string], doneSig *ui.Signal[bool], p lmarkdown.MarkdownProps, muted bool, linkBase string) ui.Element {
	return s.chatMarkdownCore(t, key, textSig.Get, doneSig.Get, true, p, muted, linkBase)
}

type chatMarkdownThemeKey struct {
	dark         bool
	spring       bool
	mono         bool
	highContrast bool
	muted        bool
	fontSize     float32
	lineH        float32
	uiFont       string
	codeFont     string
	textClarity  float32
	reduce       bool
	full         bool
	streaming    bool
}

func (s *desktop) chatMarkdownCore(t domain.Thread, key string, srcFn func() string, doneFn func() bool, useStream bool, p lmarkdown.MarkdownProps, muted bool, linkBase string) ui.Element {
	c := ui.Current()
	lineH := p.LineHeight
	if lineH <= 0 {
		lineH = 1.64
	}

	root := ui.Column().Key(key).Style(style.AlignSelf(style.Stretch))

	// Check initial source for top-level GFM <details><summary>...</summary>...</details>.
	initSrc := ui.Untrack(srcFn)
	initDone := ui.Untrack(doneFn)
	if initDone {
		if details, hasDetails := splitTopLevelMarkdownDetails(initSrc); hasDetails {
			root.Style(style.Gap(6)).Children(func() {
				for idx, segItem := range details {
					seg := segItem
					i := idx
					if !seg.isDetails {
						s.chatMarkdownWith(t, fmt.Sprintf("%s/seg-%d", key, i), seg.body, p, muted, linkBase)
						continue
					}
					detKey := fmt.Sprintf("%s/det-%d", key, i)
					openSig := ui.NewSignal(seg.defaultOpen)
					prog := panelRevealAnim(openSig.Get, s.reduceMotion, nil)
					card := ui.Column().Key(detKey).Style(
						style.AlignSelf(style.Stretch),
						style.Radius(10),
						style.Overflow(style.Clip),
						style.BorderWidth(1),
						s.palStyle(func(pal palette) style.Attr {
							tk := ltheme.TokensOf()
							return style.Of(style.Background(tk.FillQuaternary), style.BorderColor(tk.BorderSecondary))
						}),
					)
					card.Children(func() {
						hdrHov := ui.NewSignal(false)
						hdr := ui.ButtonBase().Key(detKey+"-hdr").Label(seg.summary).
							Style(
								style.Width(style.Fill),
								style.MinHeight(32),
								style.Padding(6, 10),
								style.Gap(7),
								style.Align(style.Center),
								style.Justify(style.Start),
								style.Cursor(style.CursorPointer),
								s.palStyle(func(pal palette) style.Attr {
									tk := ltheme.TokensOf()
									attrs := []style.Attr{style.Hover(style.Background(tk.FillTertiary))}
									if !s.reduceMotion() {
										attrs = append(attrs, ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 150 * time.Millisecond, Ease: ui.EaseOut}, Colors: true}))
									}
									return style.Of(attrs...)
								}),
							).
							OnHover(hdrHov.Set)
						hdr.Children(func() {
							ui.Icon(kubai.ChevronRight()).Style(
								style.FontSize(12.5),
								style.TextColor(func() style.Color {
									_ = s.pal()
									tk := ltheme.TokensOf()
									if openSig.Get() || hdrHov.Get() {
										return tk.Primary
									}
									return tk.TextSecondary
								}),
								style.NoShrink(true),
								ui.LivePose(func() style.Transform {
									return style.Transform{Rotate: prog.Get() * 90}
								}),
							)
							ui.Text(seg.summary).Style(
								style.FontSize(func() float32 {
									fs := p.FontSize
									if fs <= 0 {
										_ = s.rxInit().chatFontSize.Get()
										fs = s.chatFontSize()
									}
									return max(fs-1, 11.5)
								}),
								style.FontWeight(580),
								style.TextColor(func() style.Color {
									_ = s.pal()
									return ltheme.TokensOf().Text
								}),
								style.Grow(1),
								style.MinWidth(0),
								style.SingleLine(true),
								style.Ellipsis("…"),
							)
						}).OnClick(func() {
							openSig.Set(!openSig.Peek())
						})

						if strings.TrimSpace(seg.body) != "" {
							ui.Show(func() bool { return prog.Get() > 0.01 }, func() {
								nestedProps := p
								nestedProps.Animated = false
								nestedProps.Smoothing = 0
								ui.Column().Key(detKey+"-body").Style(
									style.Width(style.Fill),
									style.Padding(6, 12, 10, 26),
									style.BorderWidth(1, 0, 0, 0),
									style.BorderColor(func() style.Color {
										_ = s.pal()
										return ltheme.TokensOf().BorderSecondary.Alpha(0.6 * clamp01(prog.Get()))
									}),
									ui.LiveOpacity(prog),
									ui.LivePose(func() style.Transform {
										v := prog.Get()
										if v < 0.999 {
											return style.Transform{Y: (1 - v) * -6}
										}
										return style.Transform{}
									}),
								).Children(func() {
									s.chatMarkdownWith(t, fmt.Sprintf("%s/det-md-%d", key, i), seg.body, nestedProps, muted, linkBase)
								})
							})
						}
					})
				}
			})
			return root
		}
	}

	st := &chatMarkdownViewState{}
	normSrcFn := func() string {
		raw := srcFn()
		dark := s.pal().Dark
		if !st.sourceReady || st.source != raw || st.sourceDark != dark {
			if st.codeBlocks != nil && !strings.HasPrefix(raw, st.source) {
				st.codeBlocks = nil
			}
			st.source = raw
			st.sourceDark = dark
			st.normalized = normalizeMarkdownDirectives(normalizeGitHubMarkdownHTML(raw, dark))
			st.hasImages = strings.Contains(st.normalized, "![")
			st.large = len(raw) >= 3072 && strings.Count(raw, "\n") >= 32
			st.sourceReady = true
		}
		return st.normalized
	}

	persist := s.markdownStreamState(t.ID, key)

	themeKeyFn := func() chatMarkdownThemeKey {
		pal := s.pal()
		fs := p.FontSize
		if fs <= 0 {
			_ = s.rxInit().chatFontSize.Get()
			fs = s.chatFontSize()
		}
		return chatMarkdownThemeKey{
			dark:         pal.Dark,
			spring:       pal.Spring,
			mono:         pal.Mono,
			highContrast: c.Preferences().HighContrast,
			muted:        muted,
			fontSize:     fs,
			lineH:        lineH,
			uiFont:       pal.UIFont,
			codeFont:     pal.CodeFont,
			textClarity:  s.activeWallpaperTextClarity(),
			reduce:       s.reduceMotion(),
			full:         p.FullFeaturedCodeBlock,
			streaming:    useStream && !s.reduceMotion(),
		}
	}
	var timelineScroll *ui.ScrollState
	if session := s.sessions[t.ID]; session != nil {
		timelineScroll = session.timelineScroll
	}
	large := ui.NewMemo(func() bool {
		if timelineScroll == nil {
			return false
		}
		normSrcFn()
		return st.large
	})
	viewport := st.viewport.watch(root, timelineScroll, large.Get, func() bool {
		return useStream && !doneFn() && !s.reduceMotion()
	}, themeKeyFn)

	openLink := func(dest string) {
		s.openMarkdownLinkFrom(t, linkBase, dest)
	}
	resolveLocalImg := func(raw string) string {
		dest := strings.TrimSpace(raw)
		if dest == "" {
			return ""
		}
		lower := strings.ToLower(dest)
		if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "data:") {
			return ""
		}
		if parsed, ok := parseFileLinkDest(dest); ok {
			abs, _, _ := resolveFilePathForThread(parsed.Path, linkBase)
			if abs != "" && isPreviewableImagePath(abs) {
				return abs
			}
		}
		abs, _, _ := resolveFilePathForThread(dest, linkBase)
		if abs != "" && isPreviewableImagePath(abs) {
			return abs
		}
		return ""
	}

	revealed := ui.NewSignal(true)
	type renderKey struct {
		theme  chatMarkdownThemeKey
		large  bool
		window *markdownBlockWindow
	}
	root.Children(func() {
		// Block hooks rerun on source edits. Swap the Markdown view only when
		// the set of measured placeholders changes, keeping the chat row mounted.
		ui.DynamicOn(func() renderKey {
			return renderKey{themeKeyFn(), large.Get(), viewport.Get()}
		}, func(keyState renderKey) {
			tkKey := keyState.theme
			window := keyState.window
			if window != nil && window.theme != tkKey {
				window = nil
			}
			tk := ltheme.TokensOf()
			o := &mmd.Options{
				Theme: chatMarkdownThemeForClarity(tk, tkKey.spring, tkKey.muted, tkKey.fontSize, tkKey.lineH, tkKey.uiFont, tkKey.codeFont, tkKey.textClarity),
			}
			reveal := mmd.Reveal{Unit: mmd.ByCharacter, CatchUp: 120 * time.Millisecond, Fade: 300 * time.Millisecond}
			switch p.Smoothing {
			case lmarkdown.Realtime:
				reveal.Fade = 200 * time.Millisecond
			case lmarkdown.Silky:
				reveal.Fade = 360 * time.Millisecond
			}
			if persist.pacer.initialized {
				// The timeline already publishes complete, syntax-safe chunks.
				reveal.Unit = mmd.ByChunk
			}
			if persist.activeView != nil {
				snap := persist.activeView.RevealSnapshot()
				if snap.ShownBytes() >= persist.shownBefore {
					persist.shownBefore = snap.ShownBytes()
					persist.revealSnap = snap
				}
			}
			if persist.revealSnap.ShownBytes() > 0 {
				snapCopy := persist.revealSnap
				reveal.Restore = &snapCopy
			} else {
				reveal.SettledPrefix = persist.shownBefore
			}
			readSource := func() string {
				src := normSrcFn()
				if v := s.sessions[t.ID]; persist.snap || s.bgResumeSnap || (v != nil && v.snapStreamOnEnter) {
					reveal.SettledPrefix = len(src)
				}
				reveal.SettledPrefix = min(reveal.SettledPrefix, len(src))
				return src
			}
			o.Reveal = &reveal
			o.LinkIcon = fileLinkInlineIcon
			o.OnLink = openLink
			o.StyleMenu = func(m *ui.Menu) {
				styleGlassMenu(m, s.palPeek())
			}
			o.LinkMenu = func(m *ui.Menu, dest string) {
				if parsed, ok := parseFileLinkDest(dest); ok {
					absPath, _, _ := resolveFilePathForThread(parsed.Path, linkBase)
					if isLocalWebDocument(absPath) {
						m.Item(s.tr("Open in browser")).OnClick(func() {
							openLink(dest)
						})
						_, relPath, inWT := resolveFilePathForThread(absPath, t.Worktree)
						if inWT && t.ID != "" {
							m.Item(s.tr("Open source")).OnClick(func() {
								s.setShowWorkspace(true)
								s.openWorkspacePage(wsPageFiles)
								s.openFileEditor(t.ID, relPath)
							})
						}
					} else if absPath != "" && isPreviewableImagePath(absPath) {
						m.Item(s.tr("Preview image")).OnClick(func() {
							s.openImageFile(absPath, "")
						})
					} else if filepath.IsAbs(absPath) && t.ID != "" {
						m.Item(s.tr("Open file")).OnClick(func() {
							openLink(dest)
						})
					}
					if filepath.IsAbs(absPath) {
						m.Item(s.tr("Open with default app")).OnClick(func() {
							s.openFileWithDefaultApp(absPath)
						})
					}
					m.Item(s.tr("Copy path")).OnClick(func() {
						copyVal := absPath
						if copyVal == "" {
							copyVal = parsed.Path
						}
						c.Clipboard().SetText(copyVal)
					})
					if absPath != "" {
						m.Item(s.tr("Reveal in Finder")).OnClick(func() {
							s.revealFileInOS(absPath)
						})
					}
					m.Separator()
				}
				m.EditItems()
			}
			o.LoadImage = func(dest string) (ui.ImageSource, error) {
				if isRemoteImageURL(dest) {
					src, _, imgSt := s.loadRemoteMarkdownImage(dest)
					if imgSt == remoteImgReady && src != nil {
						return src, nil
					}
					return nil, os.ErrNotExist
				}
				abs := resolveLocalImg(dest)
				if abs == "" {
					return nil, os.ErrNotExist
				}
				src, _, err := s.loadPreviewImageRender(abs)
				if src == nil && err == nil {
					return nil, os.ErrNotExist
				}
				return src, err
			}

			o.Block = func(d *mdparser.Document, blockIdx int) bool {
				b := d.Block(blockIdx)
				if keyState.large && st.viewport.placeholder(d, b, window) {
					return true
				}
				if !st.hasImages || b.Kind != mdparser.Paragraph {
					return false
				}
				inlines := d.Inlines(blockIdx)
				if len(inlines) == 0 {
					return false
				}
				type mdImgSpec struct {
					dest    string
					linkURL string
					alt     string
				}
				var specs []mdImgSpec
				parseImgSpec := func(imgIdx int, linkDest string) (mdImgSpec, bool) {
					n := &inlines[imgIdx]
					if n.Kind != mdparser.Image || n.Pending {
						return mdImgSpec{}, false
					}
					alt := strings.TrimSpace(mdparser.PlainText(inlines[imgIdx+1 : n.Next]))
					if !isRemoteImageURL(n.Dest) && resolveLocalImg(n.Dest) == "" {
						return mdImgSpec{}, false
					}
					return mdImgSpec{dest: n.Dest, linkURL: linkDest, alt: alt}, true
				}
				for k := 0; k < len(inlines); k = inlines[k].Next {
					n := &inlines[k]
					switch n.Kind {
					case mdparser.Image:
						sp, ok := parseImgSpec(k, "")
						if !ok {
							return false
						}
						specs = append(specs, sp)
					case mdparser.Link:
						if n.Pending {
							return false
						}
						linkEnd := n.Next
						innerCount := 0
						for j := k + 1; j < linkEnd; j = inlines[j].Next {
							in := &inlines[j]
							switch in.Kind {
							case mdparser.Image:
								sp, ok := parseImgSpec(j, n.Dest)
								if !ok {
									return false
								}
								specs = append(specs, sp)
								innerCount++
							case mdparser.Text:
								if strings.TrimSpace(in.Text) != "" {
									return false
								}
							case mdparser.SoftBreak, mdparser.LineBreak:
							default:
								return false
							}
						}
						if innerCount == 0 {
							return false
						}
					case mdparser.Text:
						if strings.TrimSpace(n.Text) != "" {
							return false
						}
					case mdparser.SoftBreak, mdparser.LineBreak:
					default:
						return false
					}
				}
				if len(specs) == 0 {
					return false
				}

				ui.Dynamic(func() {
					_ = remoteMarkdownImgRev.Get()
					type mdImgRef struct {
						abs     string
						imgURL  string
						linkURL string
						alt     string
						src     ui.ImageSource
						size    int64
					}
					refs := make([]mdImgRef, 0, len(specs))
					for _, sp := range specs {
						if isRemoteImageURL(sp.dest) {
							src, sz, _ := s.loadRemoteMarkdownImage(sp.dest)
							alt := sp.alt
							if alt == "" {
								alt = path.Base(strings.Split(sp.dest, "?")[0])
							}
							refs = append(refs, mdImgRef{imgURL: sp.dest, linkURL: sp.linkURL, alt: alt, src: src, size: sz})
							continue
						}
						abs := resolveLocalImg(sp.dest)
						alt := sp.alt
						if alt == "" {
							alt = filepath.Base(abs)
						}
						src, sz, _ := s.loadPreviewImageRender(abs)
						refs = append(refs, mdImgRef{abs: abs, linkURL: sp.linkURL, alt: alt, src: src, size: sz})
					}
					var gallery []imageViewerItem
					galleryIdx := make([]int, len(refs))
					for i, r := range refs {
						if r.linkURL == "" && r.src != nil {
							galleryIdx[i] = len(gallery)
							pStr := r.abs
							if pStr == "" {
								pStr = r.imgURL
							}
							originKey := fmt.Sprintf("%s-mdimg-%d-%d", key, blockIdx, i)
							gallery = append(gallery, imageViewerItem{Path: pStr, Name: r.alt, Src: r.src, SizeBytes: r.size, OriginKey: originKey, OriginRadius: 10})
						} else {
							galleryIdx[i] = -1
						}
					}
					ui.Row().Key(fmt.Sprintf("%s-mdimgs-%d", key, blockIdx)).Style(style.Wrap(true), style.Gap(8), style.Align(style.Center), style.AlignSelf(style.Stretch), style.Margin(4, 0)).Children(func() {
						for idx, r := range refs {
							i := idx
							ref := r
							if ref.src == nil {
								pillAttrs := []style.Attr{
									style.Height(28),
									style.Padding(0, 10),
									style.Gap(6),
									style.Radius(8),
									style.Align(style.Center),
									style.BorderWidth(1),
									s.palStyle(func(pal palette) style.Attr {
										curTk := ltheme.TokensOf()
										a := []style.Attr{
											style.Background(curTk.FillSecondary),
											style.BorderColor(curTk.BorderSecondary),
										}
										if ref.linkURL != "" {
											a = append(a, style.Cursor(style.CursorPointer), style.Hover(style.Background(curTk.FillTertiary)))
										}
										if !s.reduceMotion() {
											a = append(a, ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 150 * time.Millisecond, Ease: ui.EaseOut}, Position: true, Size: true, Colors: true, Shadow: true}))
										}
										return style.Of(a...)
									}),
								}
								pill := ui.ButtonBase().Key(fmt.Sprintf("%s-mdimg-fb-%d-%d", key, blockIdx, i)).Label(ref.alt).Style(pillAttrs...)
								pill.Children(func() {
									ic := kubai.Image()
									if ref.linkURL != "" {
										ic = kubai.ExternalLink()
									}
									ui.Icon(ic).Style(style.FontSize(12.5), style.TextColor(func() style.Color {
										_ = s.pal()
										return ltheme.TokensOf().TextSecondary
									}), style.NoShrink(true))
									ui.Text(ref.alt).Style(style.FontSize(12), style.FontWeight(560), style.TextColor(func() style.Color {
										_ = s.pal()
										return ltheme.TokensOf().Text
									}), style.SingleLine(true))
								})
								if ref.linkURL != "" {
									pill.OnClick(func() { openLink(ref.linkURL) })
								}
								continue
							}
							iw, ih := ui.ImageSize(ref.src)
							dispW, dispH := iw, ih
							if hw, hh, hasHint := lookupMarkdownImageSizeHint(ref.imgURL); hasHint {
								switch {
								case hw > 0 && hh > 0:
									dispW, dispH = hw, hh
								case hw > 0 && iw > 0 && ih > 0:
									dispW, dispH = hw, ih*(hw/iw)
								case hh > 0 && iw > 0 && ih > 0:
									dispW, dispH = iw*(hh/ih), hh
								}
							}
							if dispW <= 0 || dispH <= 0 {
								dispW, dispH = 120, 28
							}
							isCompactBadge := dispH <= 44 && dispW <= 260
							maxW, maxH := float32(480), float32(320)
							if len(refs) > 1 && !isCompactBadge {
								maxW, maxH = 260, 200
							}
							if scale := min(maxW/dispW, maxH/dispH, 1); scale < 1 {
								dispW *= scale
								dispH *= scale
							}
							rad := float32(10)
							if isCompactBadge {
								rad = 6
							}
							cur := style.CursorZoomIn
							if ref.linkURL != "" {
								cur = style.CursorPointer
							}
							originKey := fmt.Sprintf("%s-mdimg-%d-%d", key, blockIdx, i)
							imgHov := ui.NewSignal(false)
							btn := ui.ButtonBase().Key(originKey).Label(ref.alt).
								Style(
									style.Width(dispW),
									style.Height(dispH),
									style.Radius(rad),
									style.Overflow(style.Clip),
									style.Cursor(cur),
									s.palStyle(func(pal palette) style.Attr {
										curTk := ltheme.TokensOf()
										a := []style.Attr{}
										if !isCompactBadge {
											a = append(a, style.Background(curTk.FillQuaternary), style.BorderWidth(1), style.BorderColor(curTk.BorderSecondary))
										}
										if !s.reduceMotion() {
											a = append(a,
												ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 140 * time.Millisecond, Ease: ui.EaseOut}, Position: true, Size: true, Colors: true, Shadow: true}),
												style.Pressed(style.Scale(0.96)),
											)
										}
										return style.Of(a...)
									}),
								).
								OnHover(imgHov.Set)
							if ref.linkURL == "" {
								s.registerImageOrigin(originKey, btn, rad)
							}
							srcCopy := ref.src
							btn.Children(func() {
								ui.Image(func() ui.ImageSource { return srcCopy }).
									Fit(ui.Contain).
									Style(
										style.Width(style.Fill),
										style.Height(style.Fill),
										ui.LiveOpacity(func() float32 {
											if ref.linkURL != "" {
												return 1
											}
											_ = s.rxInit().imageViewerRev.Get()
											if s.isImageOriginHidden(originKey, s.reduceMotion()) {
												return 0
											}
											return 1
										}),
									).
									Label(ref.alt)
								if !isCompactBadge && ref.linkURL == "" {
									ui.Show(imgHov.Get, func() {
										ui.Row().Style(
											style.Position(style.Absolute),
											style.Top(8),
											style.Right(8),
											style.Width(26),
											style.Height(26),
											style.Radius(7),
											style.Align(style.Center),
											style.Justify(style.Center),
											style.Background(style.RGBA(15, 23, 42, 0.72)),
										).Children(func() {
											ui.Icon(kubai.Maximize2()).Style(style.FontSize(13), style.TextColor(style.RGB(255, 255, 255)))
										})
									})
								}
							}).OnClick(func() {
								if ref.linkURL != "" {
									openLink(ref.linkURL)
								} else if gi := galleryIdx[i]; gi >= 0 && gi < len(gallery) {
									s.openImageViewerWithOrigin(gallery, gi, btn.FocusVisible())
								}
							})
						}
					})
				})
				return true
			}

			codeSize := o.Theme.FontSize * 0.875
			full := tkKey.full
			o.CodeBlock = func(b *mmd.CodeBlockView) {
				initBody := ui.Untrack(b.Code)
				if s.markdownMermaid(b, initBody, mermaidCardOptions{
					Key:          key,
					Tokens:       tk,
					Spring:       tkKey.spring,
					CodeFont:     tkKey.codeFont,
					CodeSize:     codeSize,
					ReduceMotion: tkKey.reduce,
					Full:         full,
				}) {
					return
				}
				var saved *markdownCodeState
				if timelineScroll != nil {
					if st.codeBlocks == nil {
						st.codeBlocks = make(map[int]*markdownCodeState)
					}
					lineKey := b.SourceLine()
					saved = st.codeBlocks[lineKey]
					if saved == nil {
						saved = &markdownCodeState{
							scroll:    ui.NewScrollState(),
							collapsed: ui.NewSignal(false),
						}
						st.codeBlocks[lineKey] = saved
					}
				}
				drawCode := func(codeKey string, lineHeight, padV, padH float32) ui.Element {
					el := renderSyntaxCodeReactive(
						codeKey,
						b.Code,
						b.Language,
						func() string { return tkKey.codeFont },
						codeSize,
						lineHeight,
						false,
						padV,
						padH,
					)
					if saved != nil && saved.scroll != nil {
						el.TrackScroll(saved.scroll)
					}
					return el
				}
				langLabel := code.LanguageName(b.Language)
				if strings.TrimSpace(langLabel) == "" {
					langLabel = "Code"
				}

				initTrimmed := strings.TrimRight(initBody, "\n")
				if !full && !ui.Untrack(b.Open) && !strings.Contains(initTrimmed, "\n") && utf8.RuneCountInString(initTrimmed) <= 32 {
					copiedSig := ui.NewSignal(false)
					var cancelCopy func()
					ui.OnCleanup(func() {
						if cancelCopy != nil {
							cancelCopy()
						}
					})
					snip := ui.Row().Style(
						style.AlignSelf(style.Stretch),
						style.Align(style.Center),
						style.Gap(8),
						style.Height(36),
						style.Padding(0, 8, 0, 12),
						style.Radius(tk.BorderRadius),
						style.Overflow(style.Clip),
						style.Background(func() style.Color {
							_ = s.pal()
							return ltheme.TokensOf().FillTertiary
						}),
					)
					snip.Children(func() {
						drawCode("snip-code", 1.4, 0, 0).Style(style.Grow(1), style.MinWidth(0))
						copyBtn := ui.ButtonBase().Label(s.trSig("Copy")).Style(
							style.Width(24),
							style.Height(24),
							style.Radius(6),
							style.Align(style.Center),
							style.Justify(style.Center),
							style.NoShrink(true),
							style.Cursor(style.CursorPointer),
							s.palStyle(func(pal palette) style.Attr {
								return style.Hover(style.Background(ltheme.TokensOf().FillSecondary))
							}),
						)
						copyBtn.Children(func() {
							ui.Icon(func() *ui.SVG {
								if copiedSig.Get() {
									return kubai.Check()
								}
								return kubai.Copy()
							}).Style(
								style.FontSize(12),
								style.TextColor(func() style.Color {
									_ = s.pal()
									curTk := ltheme.TokensOf()
									if copiedSig.Get() {
										return curTk.Success
									}
									return curTk.TextSecondary
								}),
							)
						}).OnClick(func() {
							c.Clipboard().SetText(strings.TrimRight(ui.Untrack(b.Code), "\n"))
							copiedSig.Set(true)
							if cancelCopy != nil {
								cancelCopy()
							}
							cancelCopy = c.After(1600*time.Millisecond, func() {
								copiedSig.Set(false)
							})
						})
					})
					return
				}

				if tkKey.spring && !tkKey.dark && full {
					copiedSig := ui.NewSignal(false)
					var cancelCopy func()
					ui.OnCleanup(func() {
						if cancelCopy != nil {
							cancelCopy()
						}
					})
					card := ui.Column().Style(
						style.Width(style.Fill),
						style.Radius(11),
						style.Overflow(style.Clip),
						style.Background(style.Hex("#FFFFFF")),
						style.BorderWidth(1),
						style.BorderColor(style.Hex("#E2DED2")),
						style.Shadow(style.BoxShadow{X: 0, Y: 3, Blur: 10, Spread: 0, Color: style.RGBA(36, 42, 53, 0.04)}),
					)
					card.Children(func() {
						hdr := ui.Row().Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 10, 0, 12), style.Gap(7), style.Align(style.Center))
						hdr.Draw(func(pt *ui.Painter, r ui.Rect) {
							pt.FillGradient(r, ui.LinearGradient{
								Angle: 90,
								Stops: []ui.GradientStop{
									{Color: style.Hex("#F8F6F0"), At: 0},
									{Color: style.Hex("#F1FAF8"), At: 1},
								},
							}, 0)
							pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 1, W: r.W, H: 1}, style.Hex("#ECE8DD"), 0)
						})
						hdr.Children(func() {
							// Antique brass gold dot (v2 Light Porcelain Code Header)
							ui.Box().Style(style.Width(6.5), style.Height(6.5), style.Radius(3.25), style.Background(style.Hex("#B8904C")), style.NoShrink(true))
							ui.Text(langLabel).Style(style.Font(tkKey.codeFont), style.FontSize(11), style.FontWeight(560), style.TextColor(tk.TextSecondary), style.SingleLine(true))
							ui.Spacer()
							copyBtn := ui.ButtonBase().Label(s.trSig("Copy")).Style(
								style.Height(22),
								style.Padding(0, 7),
								style.Gap(4),
								style.Radius(5),
								style.Align(style.Center),
								style.Cursor(style.CursorPointer),
								style.Hover(style.Background(style.Hex("#EEEBE0"))),
							)
							copyBtn.Children(func() {
								ui.Icon(func() *ui.SVG {
									if copiedSig.Get() {
										return kubai.Check()
									}
									return kubai.Copy()
								}).Style(
									style.FontSize(11),
									style.TextColor(func() style.Color {
										if copiedSig.Get() {
											return style.Hex("#117A6D")
										}
										return style.Hex("#60697A")
									}),
									style.NoShrink(true),
								)
							}).OnClick(func() {
								c.Clipboard().SetText(ui.Untrack(b.Code))
								copiedSig.Set(true)
								if cancelCopy != nil {
									cancelCopy()
								}
								cancelCopy = c.After(1600*time.Millisecond, func() {
									copiedSig.Set(false)
								})
							})
						})
						ui.Box().Style(style.Width(style.Fill)).Children(func() {
							drawCode("sc-body", 1.58, 12, 14)
						})
					})
					return
				}

				copiedSig := ui.NewSignal(false)
				var cancelCopy func()
				ui.OnCleanup(func() {
					if cancelCopy != nil {
						cancelCopy()
					}
				})
				openSig := ui.NewSignal(true)
				if saved != nil && saved.collapsed != nil {
					openSig.Set(!saved.collapsed.Peek())
				}
				codeOpenFn := func() bool {
					if !full {
						return true
					}
					return openSig.Get()
				}
				codeProg := s.animatedDisclosureProgress(codeOpenFn, s.reduceMotion)

				card := ui.Column().Style(
					style.AlignSelf(style.Stretch),
					style.Radius(tk.BorderRadius),
					style.Overflow(style.Clip),
					style.BorderWidth(1),
					s.palStyle(func(pal palette) style.Attr {
						curTk := ltheme.TokensOf()
						return style.Of(style.Background(curTk.FillQuaternary), style.BorderColor(curTk.BorderSecondary))
					}),
				)
				card.Children(func() {
					if full {
						hdrRow := ui.Row().Style(
							style.AlignSelf(style.Stretch),
							style.Height(32),
							style.Padding(0, 8, 0, 12),
							style.Gap(6),
							style.Align(style.Center),
							style.Dynamic(func() style.Attr {
								pr := codeProg.Get()
								if pr <= 0.05 {
									return style.Of()
								}
								_ = s.pal()
								return style.Of(style.BorderWidth(0, 0, 1, 0), style.BorderColor(ltheme.TokensOf().BorderSecondary.Alpha(clamp01(pr))))
							}),
						)
						hdrRow.Children(func() {
							ui.Text(langLabel).Style(
								style.Font(tkKey.codeFont),
								style.FontSize(11.5),
								style.FontWeight(540),
								style.TextColor(func() style.Color {
									_ = s.pal()
									return ltheme.TokensOf().TextSecondary
								}),
								style.SingleLine(true),
							)
							ui.Spacer()
							copyBtn := ui.ButtonBase().Label(s.trSig("Copy")).Style(
								style.Height(22),
								style.Padding(0, 7),
								style.Gap(4),
								style.Radius(5),
								style.Align(style.Center),
								style.Cursor(style.CursorPointer),
								s.palStyle(func(pal palette) style.Attr {
									return style.Hover(style.Background(ltheme.TokensOf().FillSecondary))
								}),
							)
							copyBtn.Children(func() {
								ui.Icon(func() *ui.SVG {
									if copiedSig.Get() {
										return kubai.Check()
									}
									return kubai.Copy()
								}).Style(
									style.FontSize(11.5),
									style.TextColor(func() style.Color {
										_ = s.pal()
										curTk := ltheme.TokensOf()
										if copiedSig.Get() {
											return curTk.Success
										}
										return curTk.TextSecondary
									}),
									style.NoShrink(true),
								)
							}).OnClick(func() {
								c.Clipboard().SetText(ui.Untrack(b.Code))
								copiedSig.Set(true)
								if cancelCopy != nil {
									cancelCopy()
								}
								cancelCopy = c.After(1600*time.Millisecond, func() {
									copiedSig.Set(false)
								})
							})
							toggleBtn := ui.ButtonBase().Label(s.trSig("Toggle code block")).Style(
								style.Width(22),
								style.Height(22),
								style.Radius(5),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.Cursor(style.CursorPointer),
								s.palStyle(func(pal palette) style.Attr {
									return style.Hover(style.Background(ltheme.TokensOf().FillSecondary))
								}),
							)
							toggleBtn.Children(func() {
								ui.Icon(kubai.ChevronRight()).Style(
									style.FontSize(12),
									style.TextColor(func() style.Color {
										_ = s.pal()
										return ltheme.TokensOf().TextSecondary
									}),
									ui.LivePose(func() style.Transform {
										return style.Transform{Rotate: 90 * codeProg.Get()}
									}),
								)
							}).OnClick(func() {
								next := !openSig.Peek()
								openSig.Set(next)
								if saved != nil && saved.collapsed != nil {
									saved.collapsed.Set(!next)
								}
							})
						})
					}
					s.animatedDisclosureBody("cb-body-fold", codeOpenFn, codeProg, func() {
						drawCode("cb-body", 1.58, 12, 14)
					})
				})
			}

			var mdView *mmd.ViewElement
			if tkKey.streaming {
				mdView = mmd.Stream(readSource, doneFn, o)
			} else {
				mdView = mmd.View(normSrcFn, o)
			}
			persist.activeView = mdView
			persist.mounted = true
			ui.OnCleanup(func() {
				snap := mdView.RevealSnapshot()
				if snap.ShownBytes() >= persist.shownBefore {
					persist.shownBefore = snap.ShownBytes()
					persist.revealSnap = snap
				}
				if persist.activeView == mdView {
					persist.activeView = nil
					persist.mounted = false
				}
			})
			ui.Watch(mdView.Revealed().Get, func(value, _ bool) { revealed.Set(value) })
			s.attachMarkdownSelectionActions(mdView.Element, t.ID, key, normSrcFn)
		})
		s.renderMessageAnnotationPins(s.palPeek(), t.ID, key, root)
	})

	registerChatMDRevealed(root, revealed.Get)
	return root
}

func (s *desktop) attachMarkdownSelectionActions(host ui.Element, threadID, key string, fullText func() string) {
	c := ui.Current()
	selected := ui.NewMemo(func() string { return joinSelectedMarkdownTexts(host.SelectedTexts()) })
	dismissed := ui.NewSignal("")
	var dragStart, dragEnd ui.Point
	host.OnPointer(func(ev ui.PointerEvent) {
		if ev.Button != 0 {
			return
		}
		switch ev.Kind {
		case ui.PointerPress:
			dragStart, dragEnd = ui.Point{X: ev.X, Y: ev.Y}, ui.Point{X: ev.X, Y: ev.Y}
			dismissed.Set("")
		case ui.PointerMove, ui.PointerRelease:
			dragEnd = ui.Point{X: ev.X, Y: ev.Y}
		}
	})
	add := func(text string) {
		s.addSelectionAnnotation(threadID, key, text, max(dragStart.X, dragEnd.X)+6, max(dragStart.Y, dragEnd.Y)-10)
		dismissed.Set(text)
	}
	copyText := func(text, selection string) {
		c.Clipboard().SetText(text)
		dismissed.Set(selection)
	}

	// The view's own menu forwards inline link actions. Intercept only the
	// secondary press with an active selection, keeping the view's focus.
	var selectionMenuPress bool
	host.ObserveInput(func(ev ui.InputEvent) {
		if ev.Kind != ui.InputPointerDown {
			return
		}
		secondary := ev.Button == 1 || runtime.GOOS == "darwin" && ev.Button == 0 && ev.Mods&ui.Ctrl != 0
		selectionMenuPress = secondary && selected.Peek() != ""
		if selectionMenuPress {
			c.Post(func() { selectionMenuPress = false })
		}
	})
	ui.Box().Key(key+"/sel-menu-target").Style(
		style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0), style.Right(0),
	).HitTest(func(_, _ float32, _ ui.Rect) bool {
		return selectionMenuPress
	}).KeepFocus().PopoverMenu(func(m *ui.Menu) {
		selectionMenuPress = false
		text := selected.Peek()
		if text == "" {
			return
		}
		styleGlassMenu(m, s.palPeek())
		if s.resolveAnnotationThreadID(threadID) != "" {
			m.Item(s.tr("Add to conversation")).OnClick(func() { add(text) })
			m.Separator()
		}
		m.Item(s.tr("Copy")).Shortcut(ui.Cmd, ui.KeyC).OnClick(func() { copyText(text, text) })
		if full := strings.TrimSpace(ui.Untrack(fullText)); full != "" && full != strings.TrimSpace(text) {
			m.Separator()
			m.Item(s.tr("Copy full text")).OnClick(func() { copyText(full, text) })
		}
	})

	ui.Show(func() bool {
		if host.Selecting() {
			return false
		}
		text := selected.Get()
		if text == "" || text == dismissed.Get() {
			return false
		}
		rx := s.rxInit()
		return threadID != "" || !rx.composingNew.Get() && rx.selected.Get() != ""
	}, func() {
		parts := ui.Untrack(host.SelectedTexts)
		if len(parts) == 0 {
			return
		}
		ui.AttachTo(parts[0].Element, ui.Placement{Side: ui.SideTop, Align: style.Center, Offset: 8}, func(panel ui.Element) {
			panel.Key(key + "/sel-pill").KeepFocus().Style(s.palStyle(func(p palette) style.Attr {
				return style.Of(
					style.Direction(style.Horizontal), style.Align(style.Center), style.Height(34),
					style.Padding(3), style.Radius(radiusCard), style.BorderWidth(1),
					style.BorderColor(liquidGlassBorder(p)),
					style.Shadow(style.BoxShadow{Y: 6, Blur: 20, Color: liquidGlassShadow(p)}),
					panelCornerOpenTransition(motion.Top, p.ReduceMotion, p.InstantTransition),
				)
			})).MaterialFunc(func() ui.Material { return liquidPopoverMaterial(s.pal(), false) }).Children(func() {
				button := func(id, label string, action func(string)) {
					lbl := s.trSig(label)
					ui.ButtonBase().Key(key+"/sel-pill-"+id).KeepFocus().Label(lbl).Style(
						style.Height(28), style.Padding(0, 11), style.Radius(radiusControl),
						style.Align(style.Center), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Hover(style.Background(settingsGlassHoverBg(p))), p.TransitionAttr)
						}),
					).OnClick(func() {
						if text := selected.Peek(); text != "" {
							action(text)
						}
					}).Children(func() {
						ui.Text(lbl).Style(style.FontSize(12.5), style.FontWeight(540), style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
					})
				}
				button("add", "Add to conversation", add)
				ui.Box().Style(style.Width(1), style.Height(16), style.Margin(0, 2), style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
				button("copy", "Copy", func(text string) { copyText(text, text) })
			})
		})
	})
}
