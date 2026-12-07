module kephal

go 1.27.4

require (
	github.com/Microsoft/go-winio v0.6.2
	github.com/MoeForge/moego v0.1.0-alpha.5
	github.com/MoeForge/moejs v0.1.1
	github.com/chromedp/cdproto v0.0.0-20250724212937-08a3db8b4327
	github.com/chromedp/chromedp v0.14.2
	github.com/ebitengine/purego v0.11.1
	github.com/egoist/mygo v1.0.0-beta.2
	github.com/egoist/mygo/kephalimage v0.0.0
	github.com/gobwas/ws v1.4.0
	github.com/klauspost/compress v1.20.5
	github.com/lobehub/lobe-mygo v0.0.0-20261116124832-d88b4ad7f238
	github.com/modelcontextprotocol/go-sdk v1.8.0
	github.com/sergeymakinen/go-ico v1.0.0
	github.com/yldm-tech/ai-logo/mygo v1.22.0
	golang.org/x/image v0.46.0
	golang.org/x/sys v0.48.0
	golang.org/x/text v0.43.0
	kephal-browser-engine v0.0.0
	kephal.dev/machframe v0.0.0
	modernc.org/sqlite v1.44.3
	rsc.io/qr v0.2.0
)

replace github.com/egoist/mygo/kephalimage => ./internal/mygoimage

replace github.com/lobehub/lobe-mygo => ./internal/lobemygo

replace kephal-browser-engine => ./sidecar/browser-engine

replace kephal.dev/machframe => ./sidecar/browser-engine/machframe

require (
	github.com/chromedp/sysutil v1.1.0 // indirect
	github.com/dustin/go-humanize v1.0.1 // indirect
	github.com/go-json-experiment/json v0.0.0-20250725192818-e39067aee2d2 // indirect
	github.com/go-text/typesetting v0.3.5 // indirect
	github.com/gobwas/httphead v0.1.0 // indirect
	github.com/gobwas/pool v0.2.1 // indirect
	github.com/google/jsonschema-go v0.4.3 // indirect
	github.com/google/uuid v1.6.0 // indirect
	github.com/mattn/go-isatty v0.0.20 // indirect
	github.com/ncruces/go-strftime v1.0.0 // indirect
	github.com/remyoudompheng/bigfft v0.0.0-20230129092748-24d4a6f8daec // indirect
	github.com/segmentio/asm v1.1.3 // indirect
	github.com/segmentio/encoding v0.5.4 // indirect
	github.com/sergeymakinen/go-bmp v1.0.0 // indirect
	github.com/yosida95/uritemplate/v3 v3.0.2 // indirect
	golang.org/x/exp v0.0.0-20251023183803-a4bb9ffd2546 // indirect
	golang.org/x/net v0.59.0 // indirect
	golang.org/x/oauth2 v0.35.0 // indirect
	golang.org/x/sync v0.24.0 // indirect
	golang.org/x/time v0.15.0 // indirect
	modernc.org/libc v1.67.6 // indirect
	modernc.org/mathutil v1.7.1 // indirect
	modernc.org/memory v1.11.0 // indirect
)
