//go:build !windows

package embedded

import "os/exec"

func initProcess() func()             { return func() {} }
func bindChildProcessTree(int) func() { return func() {} }
func hideCmd(*exec.Cmd)               {}
