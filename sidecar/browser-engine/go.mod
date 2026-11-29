module vortex-browser-engine

go 1.26.0

require (
	github.com/ebitengine/purego v0.11.1
	github.com/gobwas/ws v1.4.0
	golang.org/x/sys v0.48.0
	vortex.dev/machframe v0.0.0
)

replace vortex.dev/machframe => ./machframe

require (
	github.com/gobwas/httphead v0.1.0 // indirect
	github.com/gobwas/pool v0.2.1 // indirect
)
