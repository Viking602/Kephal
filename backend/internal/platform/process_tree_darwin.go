//go:build darwin

package platform

import "golang.org/x/sys/unix"

// procStat mirrors the Linux type. macOS teardown covers the owned process
// group; descendants that left it are not tracked here.
type procStat struct {
	pid, ppid, pgid int
}

func descendantProcs(int) []procStat { return nil }

func procAlive(procStat) bool { return false }

const darwinZombie = 5 // SZOMB in <sys/proc.h>

// groupsAlive reports whether any of the process groups still has a member
// that is not a zombie waiting to be reaped.
func groupsAlive(pgids []int) bool {
	for _, pgid := range pgids {
		procs, err := unix.SysctlKinfoProcSlice("kern.proc.pgrp", pgid)
		if err != nil {
			continue
		}
		for _, p := range procs {
			if p.Proc.P_stat != darwinZombie {
				return true
			}
		}
	}
	return false
}
