//go:build linux

package terminal

import (
	"fmt"
	"os"
	"strconv"
	"strings"
)

func currentUserID() string {
	return strconv.Itoa(os.Getuid())
}

// validateOSC7577PID verifies on Linux that pid exists, belongs to the current
// effective/real UID, and has controlling terminal matching ptyDev (when non-zero).
func validateOSC7577PID(pid int, ptyDev uint64) bool {
	if pid <= 0 {
		return false
	}
	statusRaw, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", pid))
	if err != nil {
		return false
	}
	myUID := os.Getuid()
	uidMatched := false
	for _, line := range strings.Split(string(statusRaw), "\n") {
		if rest, ok := strings.CutPrefix(line, "Uid:"); ok {
			fields := strings.Fields(rest)
			if len(fields) > 0 {
				if uid, uerr := strconv.Atoi(fields[0]); uerr == nil && uid == myUID {
					uidMatched = true
				}
			}
			break
		}
	}
	if !uidMatched {
		return false
	}
	if ptyDev == 0 {
		return true
	}
	statRaw, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return false
	}
	closeParen := strings.LastIndexByte(string(statRaw), ')')
	if closeParen < 0 || closeParen+2 >= len(statRaw) {
		return false
	}
	// Fields after ") ": 0=state, 1=ppid, 2=pgrp, 3=session, 4=tty_nr.
	fields := strings.Fields(string(statRaw[closeParen+2:]))
	if len(fields) <= 4 {
		return false
	}
	ttyNr, err := strconv.ParseInt(fields[4], 10, 64)
	if err != nil || ttyNr <= 0 {
		return false
	}
	return uint64(ttyNr) == ptyDev
}
