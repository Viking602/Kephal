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
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	mmd "github.com/egoist/mygo/ui/markdown"
	mdparser "github.com/egoist/mygo/ui/markdown/parser"
	"github.com/lobehub/lobe-mygo/pkg/code"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"
)

// Pure-vector full-color file-type icons (viewBox 0 0 24 24, no <text> elements
// so MyGo's native SVG rasterizer renders them sharp at every HiDPI scale).
var (
	fileIconGo = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M11.3 9.2A4.5 4.5 0 1 0 11.6 12.6H7.6" stroke="#00ADD8" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>
		<ellipse cx="17.6" cy="12" rx="4.2" ry="4.5" stroke="#00ADD8" stroke-width="2.6"/>
	</svg>`))

	fileIconTS = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="2" y="2" width="20" height="20" rx="4" fill="#3178C6"/>
		<path d="M5.2 10.5H12.2M8.7 10.5V18.3" stroke="#FFFFFF" stroke-width="2.1" stroke-linecap="round"/>
		<path d="M18.6 11.7C18 10.8 17 10.4 15.9 10.5C14.5 10.6 13.7 11.4 13.7 12.4C13.7 13.5 14.5 14 16.1 14.4C17.7 14.8 18.8 15.4 18.8 16.7C18.8 17.9 17.6 18.7 16 18.7C14.6 18.7 13.6 18.1 13 17.2" stroke="#FFFFFF" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconJS = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="2" y="2" width="20" height="20" rx="4" fill="#F0C419"/>
		<path d="M10.4 10.3V16.1C10.4 17.6 9.4 18.6 7.9 18.6C6.8 18.6 6 18.1 5.5 17.3" stroke="#1E293B" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/>
		<path d="M18.6 11.7C18 10.8 17 10.4 15.9 10.5C14.5 10.6 13.7 11.4 13.7 12.4C13.7 13.5 14.5 14 16.1 14.4C17.7 14.8 18.8 15.4 18.8 16.7C18.8 17.9 17.6 18.7 16 18.7C14.6 18.7 13.6 18.1 13 17.2" stroke="#1E293B" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconTSX = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<circle cx="12" cy="12" r="2.2" fill="#2563EB"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" stroke="#2563EB" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(60 12 12)" stroke="#2563EB" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(120 12 12)" stroke="#2563EB" stroke-width="1.7"/>
	</svg>`))

	fileIconJSX = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<circle cx="12" cy="12" r="2.2" fill="#06B6D4"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" stroke="#06B6D4" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(60 12 12)" stroke="#06B6D4" stroke-width="1.7"/>
		<ellipse cx="12" cy="12" rx="9.5" ry="3.9" transform="rotate(120 12 12)" stroke="#06B6D4" stroke-width="1.7"/>
	</svg>`))

	fileIconVue = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<polygon points="1.8,4 6.2,4 12,14 17.8,4 22.2,4 12,21.4" fill="#41B883"/>
		<polygon points="6.2,4 9.7,4 12,8 14.3,4 17.8,4 12,14" fill="#35495E"/>
	</svg>`))

	fileIconSvelte = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M16.8 4.4C14.7 2.8 11.7 3 9.8 4.7L6.3 7.8C4.8 9.2 4.4 11.4 5.3 13.2C4.6 15.1 5.2 17.4 7 18.8C9.1 20.4 12.1 20.2 14 18.5L17.5 15.4C19 14 19.4 11.8 18.5 10C19.2 8.1 18.6 5.8 16.8 4.4Z" stroke="#FF3E00" stroke-width="2.2" stroke-linejoin="round"/>
		<path d="M9.6 14.5C8.5 13.7 8.4 12.1 9.4 11.2L12.8 8.2C13.7 7.4 15.1 7.5 15.9 8.3" stroke="#FF3E00" stroke-width="2" stroke-linecap="round"/>
		<path d="M14.4 9.5C15.5 10.3 15.6 11.9 14.6 12.8L11.2 15.8C10.3 16.6 8.9 16.5 8.1 15.7" stroke="#FF3E00" stroke-width="2" stroke-linecap="round"/>
	</svg>`))

	fileIconHTML = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M8.5 7 3.2 12l5.3 5M15.5 7l5.3 5-5.3 5M13.6 5.2 10.4 18.8" stroke="#E34F26" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconCSS = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M9.5 4.2 7.2 19.8M16.8 4.2 14.5 19.8M4.5 9.2h15.6M3.9 14.8h15.6" stroke="#2563EB" stroke-width="2.3" stroke-linecap="round"/>
	</svg>`))

	fileIconSCSS = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M9.5 4.2 7.2 19.8M16.8 4.2 14.5 19.8M4.5 9.2h15.6M3.9 14.8h15.6" stroke="#CD6799" stroke-width="2.3" stroke-linecap="round"/>
	</svg>`))

	fileIconJSON = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M8.8 4.5C6.8 4.5 6.2 5.7 6.2 7.5V9.5C6.2 10.8 5.2 11.7 3.8 12C5.2 12.3 6.2 13.2 6.2 14.5V16.5C6.2 18.3 6.8 19.5 8.8 19.5" stroke="#D97706" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>
		<path d="M15.2 4.5C17.2 4.5 17.8 5.7 17.8 7.5V9.5C17.8 10.8 18.8 11.7 20.2 12C18.8 12.3 17.8 13.2 17.8 14.5V16.5C17.8 18.3 17.2 19.5 15.2 19.5" stroke="#D97706" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconMarkdown = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="2" y="4.5" width="20" height="15" rx="2.8" stroke="#3B82F6" stroke-width="2"/>
		<path d="M5.5 15.2V8.8l3.1 3.6 3.1-3.6v6.4" stroke="#3B82F6" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>
		<path d="M16.8 8.8v6.2m0 0-2.2-2.2m2.2 2.2 2.2-2.2" stroke="#3B82F6" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconPython = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M11.9 3C8.5 3 8.8 4.5 8.8 4.5V6.6H12.1V7.3H7.4C7.4 7.3 5 7 5 10.5C5 14 7 13.9 7 13.9H8.3V12.2C8.3 12.2 8.2 10.2 10.3 10.2H13.7C13.7 10.2 15.6 10.2 15.6 8.3V5.1C15.6 5.1 15.9 3 11.9 3Z" fill="#3776AB"/>
		<circle cx="10.2" cy="5.1" r="0.9" fill="#FFFFFF"/>
		<path d="M12.1 21C15.5 21 15.2 19.5 15.2 19.5V17.4H11.9V16.7H16.6C16.6 16.7 19 17 19 13.5C19 10 17 10.1 17 10.1H15.7V11.8C15.7 11.8 15.8 13.8 13.7 13.8H10.3C10.3 13.8 8.4 13.8 8.4 15.7V18.9C8.4 18.9 8.1 21 12.1 21Z" fill="#EAB308"/>
		<circle cx="13.8" cy="18.9" r="0.9" fill="#FFFFFF"/>
	</svg>`))

	fileIconRust = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<circle cx="12" cy="12" r="7.2" stroke="#DE5833" stroke-width="2.4" stroke-dasharray="3.2 2.4"/>
		<circle cx="12" cy="12" r="5" stroke="#DE5833" stroke-width="1.8"/>
		<circle cx="12" cy="12" r="2" fill="#DE5833"/>
	</svg>`))

	fileIconShell = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="2.2" y="3.8" width="19.6" height="16.4" rx="3.2" fill="#0F766E"/>
		<path d="M6.8 9.2 10.4 12l-3.6 2.8M12.4 15.2h4.8" stroke="#FFFFFF" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconEnv = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<circle cx="8.5" cy="12" r="4.5" stroke="#D97706" stroke-width="2.2"/>
		<circle cx="8.5" cy="12" r="1.3" fill="#D97706"/>
		<path d="M13 12h8M17.8 12v3M20.8 12v2.2" stroke="#D97706" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconConfig = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M4 7h16M4 12h16M4 17h16" stroke="#8B5CF6" stroke-width="2" stroke-linecap="round"/>
		<circle cx="9" cy="7" r="2.2" fill="#8B5CF6"/>
		<circle cx="15.5" cy="12" r="2.2" fill="#8B5CF6"/>
		<circle cx="10.5" cy="17" r="2.2" fill="#8B5CF6"/>
	</svg>`))

	fileIconSQL = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<ellipse cx="12" cy="6.2" rx="7.2" ry="3" stroke="#0284C7" stroke-width="2"/>
		<path d="M4.8 6.2v11.6c0 1.6 3.2 3 7.2 3s7.2-1.4 7.2-3V6.2" stroke="#0284C7" stroke-width="2"/>
		<path d="M4.8 12c0 1.6 3.2 3 7.2 3s7.2-1.4 7.2-3" stroke="#0284C7" stroke-width="1.9"/>
	</svg>`))

	fileIconDocker = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="4" y="10" width="3.4" height="3.2" rx="0.6" fill="#0EA5E9"/>
		<rect x="8.3" y="10" width="3.4" height="3.2" rx="0.6" fill="#0EA5E9"/>
		<rect x="12.6" y="10" width="3.4" height="3.2" rx="0.6" fill="#0EA5E9"/>
		<rect x="8.3" y="5.8" width="3.4" height="3.2" rx="0.6" fill="#0EA5E9"/>
		<rect x="12.6" y="5.8" width="3.4" height="3.2" rx="0.6" fill="#0EA5E9"/>
		<path d="M2.5 14.4h17.2c.8 0 1.5-.3 1.9-.9.5.9.1 2.7-1.5 3.9-1.7 1.3-4.2 2-7.4 2-5.4 0-9.6-2.2-10.2-5Z" fill="#0284C7"/>
	</svg>`))

	fileIconGit = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<circle cx="7" cy="6.5" r="2.4" stroke="#F05032" stroke-width="2.1"/>
		<circle cx="7" cy="17.5" r="2.4" stroke="#F05032" stroke-width="2.1"/>
		<circle cx="17" cy="11.5" r="2.4" stroke="#F05032" stroke-width="2.1"/>
		<path d="M7 9v6M14.6 11.5H10.5C8.5 11.5 7 10.5 7 8.9" stroke="#F05032" stroke-width="2.1" stroke-linecap="round"/>
	</svg>`))

	fileIconC = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<polygon points="12,2.4 20.3,7.2 20.3,16.8 12,21.6 3.7,16.8 3.7,7.2" fill="#00599C"/>
		<path d="M15.4 9.2A4.4 4.4 0 1 0 15.4 14.8" stroke="#FFFFFF" stroke-width="2.3" stroke-linecap="round"/>
	</svg>`))

	fileIconJava = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M6 10.5h9.5v4.5a4.5 4.5 0 0 1-4.5 4.5H10.5A4.5 4.5 0 0 1 6 15v-4.5Z" stroke="#EA2D2E" stroke-width="2" stroke-linejoin="round"/>
		<path d="M15.5 11.5H17a2.2 2.2 0 0 1 0 4.4h-1.5" stroke="#EA2D2E" stroke-width="2" stroke-linecap="round"/>
		<path d="M9.5 4.5c-.8 1 .8 2 0 3M13 4.5c-.8 1 .8 2 0 3" stroke="#EA2D2E" stroke-width="1.9" stroke-linecap="round"/>
	</svg>`))

	fileIconKotlin = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<polygon points="3.5,3.5 20.5,3.5 12,12 20.5,20.5 3.5,20.5" fill="#7F52FF"/>
		<polygon points="3.5,3.5 13,3.5 3.5,13" fill="#E44857"/>
	</svg>`))

	fileIconSwift = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="2.2" y="2.2" width="19.6" height="19.6" rx="4.5" fill="#F05138"/>
		<path d="M17.8 16.4c-.9.8-2.4 1.3-4.2 1.1-3-.3-5.7-2.2-7.4-4.7 2.2 1.2 4.4 1.6 6.1 1.1-2-1.5-3.9-3.6-5-5.8 1.9 1.3 4.1 2.5 5.9 3-1.2-1.6-2.3-3.4-2.8-5.1 2.7 1.8 5.2 4.3 6.2 7 .5 1.3.4 2.4 1.2 3.4Z" fill="#FFFFFF"/>
	</svg>`))

	fileIconRuby = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<polygon points="6.5,4.2 17.5,4.2 21.5,9.5 12,20.2 2.5,9.5" fill="#CC342D"/>
		<polyline points="2.5,9.5 21.5,9.5" stroke="#FCA5A5" stroke-width="1.4"/>
		<polyline points="8.5,4.2 12,9.5 15.5,4.2" stroke="#FCA5A5" stroke-width="1.4" stroke-linejoin="round"/>
	</svg>`))

	fileIconPHP = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<ellipse cx="12" cy="12" rx="10" ry="6.8" fill="#777BB4"/>
		<path d="M7.5 14.8V9.2h2.2a1.7 1.7 0 0 1 0 3.4H7.5M14.5 14.8V9.2h2.2a1.7 1.7 0 0 1 0 3.4h-2.2" stroke="#FFFFFF" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconGraphQL = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<polygon points="12,3.2 19.6,7.6 19.6,16.4 12,20.8 4.4,16.4 4.4,7.6" stroke="#E10098" stroke-width="1.8" stroke-linejoin="round"/>
		<polygon points="12,3.2 19.6,16.4 4.4,16.4" stroke="#E10098" stroke-width="1.6" stroke-linejoin="round"/>
		<circle cx="12" cy="3.2" r="1.6" fill="#E10098"/>
		<circle cx="19.6" cy="7.6" r="1.6" fill="#E10098"/>
		<circle cx="19.6" cy="16.4" r="1.6" fill="#E10098"/>
		<circle cx="12" cy="20.8" r="1.6" fill="#E10098"/>
		<circle cx="4.4" cy="16.4" r="1.6" fill="#E10098"/>
		<circle cx="4.4" cy="7.6" r="1.6" fill="#E10098"/>
	</svg>`))

	fileIconImage = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="2.8" y="3.8" width="18.4" height="16.4" rx="2.8" stroke="#14B8A6" stroke-width="2"/>
		<circle cx="8.5" cy="9" r="1.8" fill="#14B8A6"/>
		<path d="M3.8 17.8 9.2 12.6l3.4 3.2 2.8-2.6 4.8 4.6" stroke="#14B8A6" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>
	</svg>`))

	fileIconSVG = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M5 17.5C5 10 10.5 6.5 19 6.5" stroke="#F59E0B" stroke-width="2.1" stroke-linecap="round"/>
		<circle cx="5" cy="17.5" r="2.2" fill="#F59E0B"/>
		<circle cx="19" cy="6.5" r="2.2" fill="#F59E0B"/>
		<rect x="10.2" y="10.2" width="3.8" height="3.8" rx="0.8" fill="#EA580C"/>
	</svg>`))

	fileIconPDF = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M6 2.8h8.2L19.2 7.8v13.4a1.2 1.2 0 0 1-1.2 1.2H6a1.2 1.2 0 0 1-1.2-1.2V4A1.2 1.2 0 0 1 6 2.8Z" stroke="#DC2626" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5.2" stroke="#DC2626" stroke-width="2" stroke-linejoin="round"/>
		<path d="M8.5 14.5h7M8.5 17.5h4.5" stroke="#DC2626" stroke-width="2" stroke-linecap="round"/>
	</svg>`))

	fileIconSheet = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M6 2.8h8.2L19.2 7.8v13.4a1.2 1.2 0 0 1-1.2 1.2H6a1.2 1.2 0 0 1-1.2-1.2V4A1.2 1.2 0 0 1 6 2.8Z" stroke="#16A34A" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5.2" stroke="#16A34A" stroke-width="2" stroke-linejoin="round"/>
		<rect x="7.8" y="11.2" width="8.4" height="7.4" rx="1" stroke="#16A34A" stroke-width="1.6"/>
		<path d="M7.8 14.9h8.4M12 11.2v7.4" stroke="#16A34A" stroke-width="1.5"/>
	</svg>`))

	fileIconDoc = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M6 2.8h8.2L19.2 7.8v13.4a1.2 1.2 0 0 1-1.2 1.2H6a1.2 1.2 0 0 1-1.2-1.2V4A1.2 1.2 0 0 1 6 2.8Z" stroke="#2563EB" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5.2" stroke="#2563EB" stroke-width="2" stroke-linejoin="round"/>
		<path d="M8.4 12.2h7.2M8.4 15.2h7.2M8.4 18.2h4.6" stroke="#2563EB" stroke-width="1.8" stroke-linecap="round"/>
	</svg>`))

	fileIconSlide = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="3" y="4.5" width="18" height="12.5" rx="2.2" stroke="#EA580C" stroke-width="2"/>
		<path d="M8.2 13.5v-3M12 13.5v-5M15.8 13.5v-2" stroke="#EA580C" stroke-width="2" stroke-linecap="round"/>
		<path d="M12 17v3.2M8.5 20.2h7" stroke="#EA580C" stroke-width="1.9" stroke-linecap="round"/>
	</svg>`))

	fileIconLock = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<rect x="4.5" y="10.5" width="15" height="10.2" rx="2.4" stroke="#64748B" stroke-width="2.1"/>
		<path d="M8 10.5V7.8a4 4 0 0 1 8 0v2.7" stroke="#64748B" stroke-width="2.1" stroke-linecap="round"/>
		<circle cx="12" cy="15.6" r="1.4" fill="#64748B"/>
	</svg>`))

	fileIconFolder = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M2.5 6.2A2.2 2.2 0 0 1 4.7 4h4.7c.7 0 1.3.3 1.7.9l1.1 1.4h7.1a2.2 2.2 0 0 1 2.2 2.2v1.8H2.5V6.2Z" fill="#3B82F6"/>
		<path d="M2.5 9.2h19v8.6A2.2 2.2 0 0 1 19.3 20H4.7a2.2 2.2 0 0 1-2.2-2.2V9.2Z" fill="#60A5FA"/>
	</svg>`))

	fileIconGeneric = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">
		<path d="M6.2 2.8h7.8L19 7.8v13.2a1.2 1.2 0 0 1-1.2 1.2H6.2A1.2 1.2 0 0 1 5 21V4a1.2 1.2 0 0 1 1.2-1.2Z" stroke="#64748B" stroke-width="2" stroke-linejoin="round"/>
		<path d="M14 2.8V8h5" stroke="#64748B" stroke-width="2" stroke-linejoin="round"/>
		<path d="M8.5 12.8h7M8.5 16.3h5" stroke="#94A3B8" stroke-width="1.8" stroke-linecap="round"/>
	</svg>`))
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
	case ".svg":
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
func fileIconView(c *ui.Context, filePath string, size float32) ui.Element {
	svg := fileIconForPath(filePath)
	return ui.Image(c, svg).Size(size, size).Fit(ui.Contain).Shrink(0)
}

// folderIconView renders a crisp filled two-tone folder icon for workspace trees.
func folderIconView(c *ui.Context, size float32) ui.Element {
	return ui.Image(c, fileIconFolder).Size(size, size).Fit(ui.Contain).Shrink(0)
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
		_ = cmd.Start()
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
		sp.lastAt = now
		return src, false, false
	}
	if !sp.initialized {
		sp.initialized = true
		if !active {
			// Historical message loaded already complete: render immediately at 0 FPS.
			sp.shown = len(src)
			sp.pacingPrev = false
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
			sp.pacingPrev = false
			sp.lastAt = now
			return src[:sp.shown], false, true
		}
		sp.shown = 0
		sp.pacingPrev = false
		sp.lastAt = now
	}
	if active {
		sp.liveSeen = true
	}
	if !sp.liveSeen {
		sp.shown = len(src)
		sp.pacingPrev = false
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
	} else if dt > 350*time.Millisecond {
		dt = 350 * time.Millisecond
	}
	sp.lastAt = now

	backlog := limit - sp.shown
	// Anti-burst liquid velocity curve (bytes/sec):
	// - Brisk base (210 B/s ≈ 70 CJK chars/s) keeps trickle responsive.
	// - Soft ceiling (720 B/s ≈ 12 B/frame) during fast output so every 16ms frame
	//   stamps a distinct fade mark and forms a lush 2–4 line ink wave.
	// - Gentle escape ramp (up to 1400 B/s) for massive >1.2 KB backlogs.
	rate := 210.0 + float64(backlog)*0.55
	if rate > 720.0 {
		if backlog > 1200 {
			rate = min(720.0+float64(backlog-1200)*0.45, 1400.0)
		} else {
			rate = 720.0
		}
	}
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
		for end < limit && end-i < 16 {
			nr, sz := utf8.DecodeRuneInString(src[end:])
			if !isStreamASCIIWordByte(nr) {
				break
			}
			end += sz
		}
		if end < limit && end-i < 16 {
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
	pacer      streamPacer
	lastLen    int
	fadeUntil  time.Time
	seenBefore bool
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
		// Evict entries that are no longer actively fading to keep memory bounded.
		now := time.Now()
		for k, v := range s.mdStreamStates {
			if !v.pacer.pacingPrev && !now.Before(v.fadeUntil) {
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

// chatMarkdownRevealed reports whether a chatMarkdown element has finished both
// rate-smoothed pacing and per-span ink fade-in.
func chatMarkdownRevealed(el ui.Element) bool {
	pacing := ui.Local(el, "chat-md-pacing", func() *bool { b := false; return &b })
	if pacing != nil && *pacing != nil && **pacing {
		return false
	}
	return lmarkdown.Revealed(el)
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
		codeFg = ui.Hex("#117A6D")
		codeBg = ui.RGBA(36, 179, 162, 0.095)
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
			textFg = ui.Hex("#646D7D")
			strongFg = ui.Hex("#505968")
			codeFg = ui.Hex("#4B6463")
			codeBg = ui.RGBA(36, 179, 162, 0.065)
		} else if spring && tk.Dark {
			textFg = ui.Hex("#8E98B0")
			strongFg = ui.Hex("#A4AEC6")
			codeFg = ui.Hex("#84C6BD")
			codeBg = ui.RGBA(79, 226, 205, 0.08)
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
		primaryInk, mutedInk, subtleInk, _ := wallpaperTextInkTargets(tk.Dark)
		if muted {
			// Deepen (Light) or brighten (Dark) muted thinking/reasoning narration ink cleanly
			// with zero backing plates or chunky weights, keeping calm visual hierarchy.
			textFg = textFg.Mix(mutedInk, k*0.96)
			strongFg = strongFg.Mix(primaryInk, k*0.98)
			codeFg = codeFg.Mix(mutedInk, k*0.72)
			strongWeight = 520 + int(math.Round(float64(80*k)))
		} else {
			textFg = textFg.Mix(primaryInk, k)
			strongFg = strongFg.Mix(primaryInk, k)
			if spring && !tk.Dark {
				codeFg = codeFg.Mix(ui.Hex("#043D36"), k*0.75)
				codeBg = ui.RGBA(36, 179, 162, 0.095+0.055*k)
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
		StrongWeight:     strongWeight,
		Code:             codeFg,
		CodeBackground:   codeBg,
		CodeSize:         0.875,
		BlockSpacing:     blockSpacing,
		ItemSpacing:      itemSpacing,
		QuoteBar:         quoteBarCol,
		QuoteText:        quoteTextFg,
		QuoteBarWidth:    3,
		Alerts:           [5]ui.Color{tk.Info, tk.Success, tk.Purple, tk.Warning, tk.Error},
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
		th.Headings[i] = mmd.HeadingStyle{Size: headingSizes[i], Weight: w, Color: headingBaseFg, Top: headingTop[i], Bottom: headingBot[i]}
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
func renderSyntaxCode(c *ui.Context, key, src, lang, fontFamily string, fontSize, lineHeight float32, wrap bool, padV, padH float32) ui.Element {
	tk := ltheme.TokensOf(c)
	trimmed := strings.TrimRight(strings.TrimLeft(src, "\r\n"), " \t\r\n")
	if fontFamily == "" {
		fontFamily = defaultCodeFont
	}
	if fontSize <= 0 {
		fontSize = 12
	}
	if lineHeight <= 0 {
		lineHeight = 1.58
	}
	var outer ui.Element
	if wrap {
		outer = ui.Column(c.Key(key))
	} else {
		outer = ui.ScrollHorizontal(c.Key(key))
	}
	hl := ui.Local(outer, "code-spans", func() cachedCodeSpans { return cachedCodeSpans{} })
	if hl.src != trimmed || hl.lang != lang || hl.dark != tk.Dark {
		*hl = cachedCodeSpans{
			src:   trimmed,
			lang:  lang,
			dark:  tk.Dark,
			spans: code.Spans(code.Theme(tk), lang, trimmed),
		}
	}
	outer.AlignSelf(ui.Stretch).Direction(ui.LeftToRight).
		Font(fontFamily).FontSize(fontSize).LineHeight(lineHeight).TabSize(4)
	outer.Children(func() {
		inner := ui.Column(c).Padding(padV, padH)
		if !wrap {
			inner.Shrink(0)
		}
		inner.Children(func() {
			rt := ui.RichText(c, hl.spans...)
			if !wrap {
				rt.NoWrap()
			}
		})
	})
	return outer
}

// chatMarkdown renders Markdown with Lobe's chat typography, syntax-highlighted code blocks,
// colored inline file-type icons on file links, click-to-open in Workspace,
// and right-click file actions.
func (s *desktop) chatMarkdown(c *ui.Context, t domain.Thread, key, src string, p lmarkdown.MarkdownProps) ui.Element {
	return s.chatMarkdownWith(c, t, key, src, p, false, t.Worktree)
}

// chatMarkdownNarration renders muted editorial Markdown for reasoning/thinking narration,
// keeping bold summaries calm and whisper-light beneath primary assistant prose.
func (s *desktop) chatMarkdownNarration(c *ui.Context, t domain.Thread, key, src string, p lmarkdown.MarkdownProps) ui.Element {
	return s.chatMarkdownWith(c, t, key, src, p, true, t.Worktree)
}

func (s *desktop) chatMarkdownWith(c *ui.Context, t domain.Thread, key, src string, p lmarkdown.MarkdownProps, muted bool, linkBase string) ui.Element {
	tk := ltheme.TokensOf(c)
	spring := s.prefs.Theme == "spring-missive"
	uiFont := s.uiFontFamily()
	codeFont := s.codeFontFamily()
	fontSize := p.FontSize
	if fontSize <= 0 {
		fontSize = s.chatFontSize()
	}
	lineH := p.LineHeight
	if lineH <= 0 {
		lineH = 1.64
	}

	root := ui.Column(c.Key(key)).AlignSelf(ui.Stretch)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	st := *ui.Local(root, "chat-md", func() *chatMarkdownViewState { return &chatMarkdownViewState{} })
	sourceChanged := st.source != src
	if sourceChanged {
		if st.codeBlocks != nil && !strings.HasPrefix(src, st.source) {
			st.codeBlocks = nil
		}
		st.source = src
		st.large = len(src) >= 3072 && strings.Count(src, "\n") >= 32
		st.details, st.hasDetails = splitTopLevelMarkdownDetails(src)
		st.sourceReady = false
	}

	// Render top-level GFM <details><summary>...</summary>...</details> as genuine
	// interactive collapsible disclosure cards with smooth chevron rotation & reveal.
	if st.hasDetails {
		root.Gap(6).Children(func() {
			for idx, segItem := range st.details {
				seg := segItem
				i := idx
				if !seg.isDetails {
					s.chatMarkdownWith(c, t, fmt.Sprintf("%s/seg-%d", key, i), seg.body, p, muted, linkBase)
					continue
				}
				detKey := fmt.Sprintf("%s/det-%d", key, i)
				card := ui.Column(c.Key(detKey)).AlignSelf(ui.Stretch).Radius(10).Clip().
					Background(tk.FillQuaternary).Border(1, tk.BorderSecondary)
				openPtr := ui.Local(card, "det-open", func() *bool { v := seg.defaultOpen; return &v })
				isOpen := **openPtr
				prog := panelRevealProgress(card, "det-prog", isOpen, reduceMotion, false)
				card.Children(func() {
					hdr := ui.ButtonBase(c.Key(detKey+"-hdr")).Label(seg.summary).
						FillWidth().MinHeight(32).Padding(6, 10).Gap(7).
						AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
					if !reduceMotion {
						hdr.Transition(ui.ElementTransition{Duration: 150 * time.Millisecond})
						if hdr.Pressed() {
							hdr.Scale(0.988, 0.988)
						}
					}
					if hdr.Hovered() {
						hdr.Background(tk.FillTertiary)
					}
					hdr.Children(func() {
						chevCol := tk.TextSecondary
						if isOpen || hdr.Hovered() {
							chevCol = tk.Primary
						}
						ui.Icon(c, kubai.ChevronRight()).FontSize(12.5).TextColor(chevCol).
							Rotate(prog * 90).Shrink(0)
						ui.Text(c, seg.summary).FontSize(max(fontSize-1, 11.5)).FontWeight(580).
							TextColor(tk.Text).Grow(1).MinWidth(0).SingleLine().Ellipsis("…")
					}).OnClick(func() {
						**openPtr = !**openPtr
					})

					if prog > 0.01 && strings.TrimSpace(seg.body) != "" {
						bodyWrap := ui.Column(c.Key(detKey+"-body")).FillWidth().
							Padding(6, 12, 10, 26).
							BorderWidth(1, 0, 0, 0).BorderColor(tk.BorderSecondary.Alpha(0.6 * prog)).
							Opacity(prog)
						if prog < 0.999 {
							bodyWrap.Translate(0, (1-prog)*-6)
						}
						nestedProps := p
						nestedProps.Animated = false
						nestedProps.Smoothing = 0
						bodyWrap.Children(func() {
							s.chatMarkdownWith(c, t, fmt.Sprintf("%s/det-md-%d", key, i), seg.body, nestedProps, muted, linkBase)
						})
					}
				})
			}
		})
		return root
	}

	textClarity := s.activeWallpaperTextClarity(c)
	styleChanged := !st.set || st.dark != tk.Dark || st.spring != spring || st.muted != muted ||
		st.fontSize != fontSize || st.lineH != lineH || st.uiFont != uiFont || st.codeFont != codeFont ||
		st.textClarity != textClarity
	if styleChanged {
		st.opts.Theme = chatMarkdownThemeForClarity(tk, spring, muted, fontSize, lineH, uiFont, codeFont, textClarity)
		st.dark, st.spring, st.muted, st.fontSize, st.lineH = tk.Dark, spring, muted, fontSize, lineH
		st.uiFont, st.codeFont, st.textClarity, st.set = uiFont, codeFont, textClarity, true
	}
	remeasureBlocks := styleChanged
	if !st.sourceReady || st.sourceDark != tk.Dark {
		previous := st.normalized
		st.normalized = normalizeMarkdownDirectives(normalizeGitHubMarkdownHTML(src, tk.Dark))
		if st.large && (previous == "" || !strings.HasPrefix(st.normalized, previous)) {
			remeasureBlocks = true
		}
		st.hasImages = strings.Contains(st.normalized, "![")
		st.sourceDark, st.sourceReady = tk.Dark, true
	}
	o := &st.opts
	now := c.Now()
	normSrc := st.normalized

	// Detect ui.List unmount -> remount: if this markdown entry was already rendered before
	// (persist.seenBefore) and its DOM/element node just mounted fresh (firstMount), snap all
	// already-present text immediately with zero re-typing or ink-fade replay.
	mounted := ui.Local(root, "chat-md-mounted", func() *bool { b := false; return &b })
	firstMount := !**mounted
	**mounted = true
	persist := s.markdownStreamState(t.ID, key)
	remounted := firstMount && persist.seenBefore
	if len(normSrc) > 0 {
		persist.seenBefore = true
	}

	displaySrc := normSrc
	pacing := false
	snapped := false
	sessionSnap := false
	if v := s.sessions[t.ID]; v != nil {
		sessionSnap = v.snapStreamOnEnter
	}
	snapNow := s.bgResumeSnap || remounted || sessionSnap
	usePacer := p.Smoothing == lmarkdown.Silky || p.Animated || persist.pacer.liveSeen
	if usePacer {
		displaySrc, pacing, snapped = persist.pacer.stepWithOpts(now, normSrc, p.Animated, reduceMotion, snapNow)
		if pacing {
			// Pace streaming text reveal at ~60 FPS via c.After instead of pinning
			// rt.animating=true at 240-500Hz full Markdown re-layouts on high-refresh displays.
			c.After(16 * time.Millisecond)
		}
	}
	// streamPacer already paces and snaps to syntax-safe Markdown boundaries (complete
	// links, table rows, emphasis delimiters, code fences). Give mmd.Stream a 1µs CatchUp
	// so high-refresh displays (120/144/240Hz) never split an atomic link or table row back
	// apart mid-frame while still stamping a fresh revealMark for the smooth ink bloom.
	reveal := mmd.Reveal{Unit: mmd.ByCharacter, CatchUp: 1 * time.Microsecond, Fade: 360 * time.Millisecond}
	switch p.Smoothing {
	case lmarkdown.Realtime:
		reveal.Fade = 200 * time.Millisecond
	case lmarkdown.Silky:
		reveal.Fade = 680 * time.Millisecond
	}
	if reduceMotion || snapped || snapNow {
		persist.fadeUntil = time.Time{}
		reveal = mmd.Reveal{Unit: mmd.AtOnce, Fade: -1}
	} else if len(displaySrc) > persist.lastLen && (p.Animated || persist.pacer.liveSeen) {
		persist.fadeUntil = now.Add(reveal.Fade)
	}
	persist.lastLen = len(displaySrc)
	fading := !reduceMotion && !persist.fadeUntil.IsZero() && now.Before(persist.fadeUntil)
	if fading {
		// Markdown drives visible ink fades. The deadline also clears our reveal
		// flag when the renderer has no visible span to animate.
		c.After(persist.fadeUntil.Sub(now))
	} else {
		persist.fadeUntil = time.Time{}
	}
	o.Reveal = &reveal
	o.LinkIcon = fileLinkInlineIcon
	openLink := func(dest string) {
		s.openMarkdownLinkFrom(t, linkBase, dest)
	}
	o.OnLink = openLink
	o.LinkMenu = func(m *ui.Menu, dest string) {
		if parsed, ok := parseFileLinkDest(dest); ok {
			absPath, _, _ := resolveFilePathForThread(parsed.Path, linkBase)
			if isLocalWebDocument(absPath) {
				if m.Item(s.tr("Open in browser")).Chosen() {
					openLink(dest)
				}
				_, relPath, inWT := resolveFilePathForThread(absPath, t.Worktree)
				if inWT && t.ID != "" && m.Item(s.tr("Open source")).Chosen() {
					s.prefs.ShowWorkspace = true
					s.openWorkspacePage(wsPageFiles)
					s.openFileEditor(t.ID, relPath)
				}
			} else if absPath != "" && isPreviewableImagePath(absPath) {
				if m.Item(s.tr("Preview image")).Chosen() {
					s.openImageFile(absPath, "")
				}
			} else if filepath.IsAbs(absPath) && t.ID != "" {
				if m.Item(s.tr("Open file")).Chosen() {
					openLink(dest)
				}
			}
			if filepath.IsAbs(absPath) && m.Item(s.tr("Open with default app")).Chosen() {
				s.openFileWithDefaultApp(absPath)
			}
			if m.Item(s.tr("Copy path")).Chosen() {
				copyVal := absPath
				if copyVal == "" {
					copyVal = parsed.Path
				}
				c.WriteClipboard(copyVal)
			}
			if absPath != "" {
				if m.Item(s.tr("Reveal in Finder")).Chosen() {
					s.revealFileInOS(absPath)
				}
			}
			m.Separator()
		}
		m.EditItems()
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
	o.LoadImage = func(dest string) (ui.ImageSource, error) {
		if isRemoteImageURL(dest) {
			src, _, st := s.loadRemoteMarkdownImage(dest)
			if st == remoteImgReady && src != nil {
				return src, nil
			}
			return nil, os.ErrNotExist
		}
		abs := resolveLocalImg(dest)
		if abs == "" {
			return nil, os.ErrNotExist
		}
		src, _, err := loadPreviewImageSource(abs)
		return src, err
	}
	streamNow := (p.Animated || pacing || fading) && !reduceMotion
	windowBlocks := st.large && s.sessions[t.ID] != nil
	canSkip := windowBlocks && st.viewport.canSkip(c, root, s.sessions[t.ID], remeasureBlocks, streamNow)
	o.Block = func(bc *ui.Context, d *mdparser.Document, blockIdx int) bool {
		b := d.Block(blockIdx)
		if windowBlocks && st.viewport.placeholder(bc, d, b, canSkip, st.hasImages, streamNow) {
			return true
		}
		if !st.hasImages || b.Kind != mdparser.Paragraph {
			return false
		}
		inlines := d.Inlines(blockIdx)
		if len(inlines) == 0 {
			return false
		}
		type mdImgRef struct {
			abs     string
			imgURL  string
			linkURL string
			alt     string
			src     ui.ImageSource
			size    int64
			remote  bool
			state   remoteImageState
		}
		var refs []mdImgRef
		parseImgNode := func(imgIdx int, linkDest string) (mdImgRef, bool) {
			n := &inlines[imgIdx]
			if n.Kind != mdparser.Image || n.Pending {
				return mdImgRef{}, false
			}
			alt := strings.TrimSpace(mdparser.PlainText(inlines[imgIdx+1 : n.Next]))
			if isRemoteImageURL(n.Dest) {
				src, sz, st := s.loadRemoteMarkdownImage(n.Dest)
				if alt == "" {
					alt = path.Base(strings.Split(n.Dest, "?")[0])
				}
				return mdImgRef{
					imgURL:  n.Dest,
					linkURL: linkDest,
					alt:     alt,
					src:     src,
					size:    sz,
					remote:  true,
					state:   st,
				}, true
			}
			abs := resolveLocalImg(n.Dest)
			if abs == "" {
				return mdImgRef{}, false
			}
			if alt == "" {
				alt = filepath.Base(abs)
			}
			src, sz, _ := loadPreviewImageSource(abs)
			return mdImgRef{
				abs:     abs,
				linkURL: linkDest,
				alt:     alt,
				src:     src,
				size:    sz,
			}, true
		}

		for k := 0; k < len(inlines); k = inlines[k].Next {
			n := &inlines[k]
			switch n.Kind {
			case mdparser.Image:
				ref, ok := parseImgNode(k, "")
				if !ok {
					return false
				}
				refs = append(refs, ref)
			case mdparser.Link:
				if n.Pending {
					return false
				}
				// Match linked images / action badges such as [![Fix in Cursor](img)](url).
				linkEnd := n.Next
				innerCount := 0
				for j := k + 1; j < linkEnd; j = inlines[j].Next {
					in := &inlines[j]
					switch in.Kind {
					case mdparser.Image:
						ref, ok := parseImgNode(j, n.Dest)
						if !ok {
							return false
						}
						refs = append(refs, ref)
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
		if len(refs) == 0 {
			return false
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
				gallery = append(gallery, imageViewerItem{Path: pStr, Name: r.alt, Src: r.src, SizeBytes: r.size})
			} else {
				galleryIdx[i] = -1
			}
		}
		ui.Row(bc.Key(fmt.Sprintf("%s-mdimgs-%d", key, blockIdx))).Wrap().Gap(8).AlignItems(ui.Center).AlignSelf(ui.Stretch).Margin(4, 0).Children(func() {
			for idx, r := range refs {
				i := idx
				ref := r
				if ref.src == nil {
					// While loading or offline, render linked badges (like "Fix in Cursor" / "Fix in Web")
					// as sleek clickable glass pills instead of raw HTML or broken boxes!
					pill := ui.ButtonBase(bc.Key(fmt.Sprintf("%s-mdimg-fb-%d-%d", key, blockIdx, i))).Label(ref.alt).
						Height(28).Padding(0, 10).Gap(6).Radius(8).AlignItems(ui.Center).
						Background(tk.FillSecondary).Border(1, tk.BorderSecondary).Transition(ui.ElementTransition{Duration: 150 * time.Millisecond})
					if ref.linkURL != "" {
						pill.Cursor(ui.CursorPointer)
						if pill.Hovered() {
							pill.Background(tk.FillTertiary)
						}
						if !reduceMotion && pill.Pressed() {
							pill.Scale(0.96, 0.96)
						}
					}
					pill.Children(func() {
						ic := kubai.Image()
						if ref.linkURL != "" {
							ic = kubai.ExternalLink()
						}
						ui.Icon(bc, ic).FontSize(12.5).TextColor(tk.TextSecondary).Shrink(0)
						ui.Text(bc, ref.alt).FontSize(12).FontWeight(560).TextColor(tk.Text).SingleLine()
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
				cur := ui.CursorZoomIn
				if ref.linkURL != "" {
					cur = ui.CursorPointer
				}
				btn := ui.ButtonBase(bc.Key(fmt.Sprintf("%s-mdimg-%d-%d", key, blockIdx, i))).Label(ref.alt).
					Size(dispW, dispH).Radius(rad).Clip().Cursor(cur).Transition(ui.ElementTransition{Duration: 140 * time.Millisecond})
				if !isCompactBadge {
					btn.Background(tk.FillQuaternary).Border(1, tk.BorderSecondary)
				}
				if !reduceMotion && btn.Pressed() {
					btn.Scale(0.96, 0.96)
				}
				btn.Children(func() {
					ui.Image(bc, ref.src).Fill().Fit(ui.Contain).Label(ref.alt)
					if btn.Hovered() && !isCompactBadge && ref.linkURL == "" {
						ui.Row(bc).Absolute().Top(8).Right(8).Size(26, 26).Radius(7).Center().
							Background(ui.RGBA(15, 23, 42, 0.72)).Children(func() {
							ui.Icon(bc, kubai.Maximize2()).FontSize(13).TextColor(ui.RGB(255, 255, 255))
						})
					}
				}).OnClick(func() {
					if ref.linkURL != "" {
						openLink(ref.linkURL)
					} else if gi := galleryIdx[i]; gi >= 0 && gi < len(gallery) {
						s.openImageViewer(gallery, gi)
					}
				})
			}
		})
		return true
	}

	// The Markdown renderer adds a layout container to every block when a
	// block override is installed. Only image galleries need that override.
	if !st.hasImages && !windowBlocks {
		o.Block = nil
	}
	codeSize := o.Theme.FontSize * 0.875
	full := p.FullFeaturedCodeBlock
	o.CodeBlock = func(c *ui.Context, b *mmd.CodeBlockView) {
		body := b.Code()
		if s.markdownMermaid(c, b, body, tk.Dark) {
			return
		}
		trimmed := strings.TrimRight(body, "\n")
		var saved *markdownCodeState
		if windowBlocks {
			if st.codeBlocks == nil {
				st.codeBlocks = make(map[int]*markdownCodeState)
			}
			saved = st.codeBlocks[b.Index]
			if saved == nil {
				saved = &markdownCodeState{}
				st.codeBlocks[b.Index] = saved
			}
		}
		drawCode := func(key, source string, lineHeight, padV, padH float32) ui.Element {
			el := renderSyntaxCode(c, key, source, b.Language, codeFont, codeSize, lineHeight, false, padV, padH)
			if saved != nil {
				el.TrackScroll(&saved.scroll)
			}
			return el
		}
		langLabel := code.LanguageName(b.Language)
		if strings.TrimSpace(langLabel) == "" {
			langLabel = "Code"
		}
		if !full && !strings.Contains(trimmed, "\n") && utf8.RuneCountInString(trimmed) <= 32 {
			snip := ui.Row(c).AlignSelf(ui.Stretch).AlignItems(ui.Center).Gap(8).Height(36).Padding(0, 8, 0, 12).
				Radius(tk.BorderRadius).Clip().Background(tk.FillTertiary)
			copiedAt := ui.Local(snip, "snip-copied", func() time.Time { return time.Time{} })
			snip.Children(func() {
				drawCode("snip-code", trimmed, 1.4, 0, 0).Grow(1).MinWidth(0)
				copied := !copiedAt.IsZero() && c.Now().Sub(*copiedAt) < 1600*time.Millisecond
				copyCol := tk.TextSecondary
				copyIcon := kubai.Copy()
				if copied {
					copyCol = tk.Success
					copyIcon = kubai.Check()
				}
				copyBtn := ui.ButtonBase(c).Label(s.tr("Copy")).Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
				if copyBtn.Hovered() {
					copyBtn.Background(tk.FillSecondary)
				}
				copyBtn.Children(func() {
					ui.Icon(c, copyIcon).FontSize(12).TextColor(copyCol)
				}).OnClick(func() {
					c.WriteClipboard(trimmed)
					*copiedAt = c.Now()
				})
			})
			return
		}
		if spring && !tk.Dark && full {
			card := ui.Column(c).FillWidth().Radius(11).Clip().Background(ui.Hex("#FFFFFF")).
				Border(1, ui.Hex("#E2DED2")).Shadow(0, 3, 10, 0, ui.RGBA(36, 42, 53, 0.04))
			copiedAt := ui.Local(card, "sc-copied", func() time.Time { return time.Time{} })
			card.Children(func() {
				hdr := ui.Row(c).FillWidth().Height(30).Padding(0, 10, 0, 12).Gap(7).AlignItems(ui.Center)
				hdr.Draw(func(pt *ui.Painter, r ui.Rect) {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 90,
						Stops: []ui.GradientStop{
							{Color: ui.Hex("#F8F6F0"), At: 0},
							{Color: ui.Hex("#F1FAF8"), At: 1},
						},
					}, 0)
					pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 1, W: r.W, H: 1}, ui.Hex("#ECE8DD"), 0)
				})
				hdr.Children(func() {
					// Antique brass gold dot (v2 Light Porcelain Code Header)
					ui.Box(c).Size(6.5, 6.5).Radius(3.25).Background(ui.Hex("#B8904C")).Shrink(0)
					ui.Text(c, langLabel).Font(codeFont).FontSize(11).FontWeight(560).TextColor(ui.Hex("#515A6A")).SingleLine()
					ui.Spacer(c)
					copied := !copiedAt.IsZero() && c.Now().Sub(*copiedAt) < 1600*time.Millisecond
					copyBtn := ui.ButtonBase(c).Label(s.tr("Copy")).Height(22).Padding(0, 7).Gap(4).Radius(5).
						AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if copyBtn.Hovered() {
						copyBtn.Background(ui.Hex("#EEEBE0"))
					}
					copyCol := ui.Hex("#60697A")
					copyIcon := kubai.Copy()
					if copied {
						copyCol = ui.Hex("#117A6D")
						copyIcon = kubai.Check()
					}
					copyBtn.Children(func() {
						ui.Icon(c, copyIcon).FontSize(11).TextColor(copyCol).Shrink(0)
					}).OnClick(func() {
						c.WriteClipboard(body)
						*copiedAt = c.Now()
					})
				})
				ui.Box(c).FillWidth().Background(ui.Hex("#FFFFFF")).Children(func() {
					drawCode("sc-body", body, 1.58, 12, 14)
				})
			})
			return
		}
		card := ui.Column(c).AlignSelf(ui.Stretch).Radius(tk.BorderRadius).Clip().
			Background(tk.FillQuaternary).Border(1, tk.BorderSecondary)
		copiedAt := ui.Local(card, "cb-copied", func() time.Time { return time.Time{} })
		open := ui.Local(card, "cb-open", func() bool { return true })
		if saved != nil {
			*open = !saved.collapsed
		}
		codeOpen := !full || *open
		codeProg := s.animatedDisclosureProgress(card, "cb-fold", codeOpen, reduceMotion)
		card.Children(func() {
			if full {
				hdrRow := ui.Row(c).AlignSelf(ui.Stretch).Height(32).Padding(0, 8, 0, 12).Gap(6).AlignItems(ui.Center)
				if codeProg > 0.05 {
					hdrRow.BorderWidth(0, 0, 1, 0).BorderColor(tk.BorderSecondary.Alpha(clamp01(codeProg)))
				}
				hdrRow.Children(func() {
					ui.Text(c, langLabel).Font(codeFont).FontSize(11.5).FontWeight(540).TextColor(tk.TextSecondary).SingleLine()
					ui.Spacer(c)
					copied := !copiedAt.IsZero() && c.Now().Sub(*copiedAt) < 1600*time.Millisecond
					copyCol := tk.TextSecondary
					copyIcon := kubai.Copy()
					if copied {
						copyCol = tk.Success
						copyIcon = kubai.Check()
					}
					copyBtn := ui.ButtonBase(c).Label(s.tr("Copy")).Height(22).Padding(0, 7).Gap(4).Radius(5).
						AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if copyBtn.Hovered() {
						copyBtn.Background(tk.FillSecondary)
					}
					copyBtn.Children(func() {
						ui.Icon(c, copyIcon).FontSize(11.5).TextColor(copyCol).Shrink(0)
					}).OnClick(func() {
						c.WriteClipboard(body)
						*copiedAt = c.Now()
					})
					toggleBtn := ui.ButtonBase(c).Label(s.tr("Toggle code block")).Size(22, 22).Radius(5).Center().Cursor(ui.CursorPointer)
					if toggleBtn.Hovered() {
						toggleBtn.Background(tk.FillSecondary)
					}
					toggleBtn.Children(func() {
						ui.Icon(c, kubai.ChevronRight()).FontSize(12).TextColor(tk.TextSecondary).Rotate(90 * codeProg)
					}).OnClick(func() {
						*open = !*open
						if saved != nil {
							saved.collapsed = !*open
						}
					})
				})
			}
			s.animatedDisclosureBody(c, card, "cb-body-fold", codeOpen, codeProg, func() {
				drawCode("cb-body", body, 1.58, 12, 14)
			})
		})
	}

	selPalette := s.framePalette
	if selPalette.Text.A == 0 {
		selPalette = resolvePalette(s.prefs.Theme, tk.Dark, c.Preferences())
	}
	var md ui.Element
	root.Children(func() {
		if streamNow {
			md = mmd.Stream(c, displaySrc, o)
		} else {
			md = mmd.View(c, displaySrc, o)
		}
		s.renderMessageAnnotationPins(c, selPalette, t.ID, key, root)
	})
	pFlag := ui.Local(md, "chat-md-pacing", func() *bool { b := false; return &b })
	**pFlag = pacing || fading

	var selectedParts []ui.SelectedText
	if md.FocusWithin() {
		selectedParts = md.SelectedTexts()
	}
	hasSel := len(selectedParts) > 0
	selText := ""
	if hasSel {
		selText = joinSelectedMarkdownTexts(selectedParts)
	}
	s.attachSelectionContextMenu(c, selPalette, root, t.ID, key, hasSel, selText, strings.TrimSpace(normSrc))
	return md
}
