//go:build linux

package platform

import (
	"os"
	"slices"
	"strconv"
	"strings"
)

// procStat is the part of /proc/<pid>/stat that process-tree teardown needs.
type procStat struct {
	pid, ppid, pgid int
	start           uint64 // clock ticks since boot; tells a reused pid apart
	zombie          bool
}

func readProcStat(pid int) (procStat, bool) {
	raw, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return procStat{}, false
	}
	// comm (field 2) may hold spaces and parens, so split after the last ')'.
	s := string(raw)
	i := strings.LastIndexByte(s, ')')
	if i < 0 {
		return procStat{}, false
	}
	f := strings.Fields(s[i+1:])
	if len(f) < 20 {
		return procStat{}, false
	}
	ppid, _ := strconv.Atoi(f[1])
	pgid, _ := strconv.Atoi(f[2])
	start, _ := strconv.ParseUint(f[19], 10, 64)
	return procStat{pid: pid, ppid: ppid, pgid: pgid, start: start, zombie: f[0] == "Z"}, true
}

// descendantProcs snapshots every live descendant of root, including ones that
// moved to their own process group or session (GNU timeout, setsid, Node
// detached children). It must run before root is signalled: once a parent
// dies its children are reparented and the link to root is gone.
func descendantProcs(root int) []procStat {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	children := make(map[int][]procStat)
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid == root {
			continue
		}
		if st, ok := readProcStat(pid); ok && !st.zombie {
			children[st.ppid] = append(children[st.ppid], st)
		}
	}
	var out []procStat
	queue := []int{root}
	for len(queue) > 0 {
		pid := queue[0]
		queue = queue[1:]
		for _, c := range children[pid] {
			out = append(out, c)
			queue = append(queue, c.pid)
		}
	}
	return out
}

// groupsAlive reports whether any of the process groups still has a member
// that is not a zombie waiting to be reaped.
func groupsAlive(pgids []int) bool {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return false
	}
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		if st, ok := readProcStat(pid); ok && !st.zombie && slices.Contains(pgids, st.pgid) {
			return true
		}
	}
	return false
}

// procAlive reports whether the exact process from the snapshot still runs.
func procAlive(p procStat) bool {
	st, ok := readProcStat(p.pid)
	return ok && !st.zombie && st.start == p.start
}
