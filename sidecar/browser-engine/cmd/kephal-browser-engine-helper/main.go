package main

import (
	"os"
	"runtime"

	"kephal-browser-engine/internal/cef"
)

func init() {
	runtime.LockOSThread()
}

func main() {
	code := cef.ExecuteSubprocess()
	if code >= 0 {
		os.Exit(code)
	}
}
