//go:build linux

package sandbox

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

func landlockABI() int {
	abi, _, errno := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET, 0, 0, unix.LANDLOCK_CREATE_RULESET_VERSION)
	if errno != 0 {
		return 0
	}
	return int(abi)
}

const (
	llRead     = unix.LANDLOCK_ACCESS_FS_EXECUTE | unix.LANDLOCK_ACCESS_FS_READ_FILE | unix.LANDLOCK_ACCESS_FS_READ_DIR
	llFileOnly = unix.LANDLOCK_ACCESS_FS_EXECUTE | unix.LANDLOCK_ACCESS_FS_WRITE_FILE | unix.LANDLOCK_ACCESS_FS_READ_FILE |
		unix.LANDLOCK_ACCESS_FS_TRUNCATE | unix.LANDLOCK_ACCESS_FS_IOCTL_DEV
)

func llHandled(abi int) uint64 {
	h := uint64(unix.LANDLOCK_ACCESS_FS_EXECUTE | unix.LANDLOCK_ACCESS_FS_WRITE_FILE | unix.LANDLOCK_ACCESS_FS_READ_FILE |
		unix.LANDLOCK_ACCESS_FS_READ_DIR | unix.LANDLOCK_ACCESS_FS_REMOVE_DIR | unix.LANDLOCK_ACCESS_FS_REMOVE_FILE |
		unix.LANDLOCK_ACCESS_FS_MAKE_CHAR | unix.LANDLOCK_ACCESS_FS_MAKE_DIR | unix.LANDLOCK_ACCESS_FS_MAKE_REG |
		unix.LANDLOCK_ACCESS_FS_MAKE_SOCK | unix.LANDLOCK_ACCESS_FS_MAKE_FIFO | unix.LANDLOCK_ACCESS_FS_MAKE_BLOCK |
		unix.LANDLOCK_ACCESS_FS_MAKE_SYM)
	if abi >= 2 {
		h |= unix.LANDLOCK_ACCESS_FS_REFER
	}
	if abi >= 3 {
		h |= unix.LANDLOCK_ACCESS_FS_TRUNCATE
	}
	if abi >= 5 {
		h |= unix.LANDLOCK_ACCESS_FS_IOCTL_DEV
	}
	return h
}

// readRootsExcept returns directories that together grant read access to the whole
// filesystem except the hidden paths: for each hidden path every sibling along
// its ancestry is listed instead of the ancestor itself.
func readRootsExcept(hidden []string) []string {
	var hide []string
	for _, h := range hidden {
		if h = filepath.Clean(h); h != "/" && filepath.IsAbs(h) {
			hide = append(hide, h)
		}
	}
	if len(hide) == 0 {
		return []string{"/"}
	}
	var out []string
	var walk func(dir string)
	walk = func(dir string) {
		entries, err := os.ReadDir(dir)
		if err != nil {
			return
		}
		for _, e := range entries {
			p := filepath.Join(dir, e.Name())
			switch {
			case slices.Contains(hide, p):
			case slices.ContainsFunc(hide, func(h string) bool { return strings.HasPrefix(h, p+"/") }):
				walk(p)
			default:
				out = append(out, p)
			}
		}
	}
	walk("/")
	return out
}

// RunLandlockHelper implements `kephal sandbox-landlock [--ro P] [--rw P] [--hide P]
// [--no-net] [--chdir D] -- CMD ARGS...`: it restricts itself with Landlock and
// execs CMD, which inherits the ruleset.
func RunLandlockHelper(args []string, stderr io.Writer) int {
	// Landlock and no_new_privs apply to the calling thread; exec from that same
	// thread so the target inherits the restricted credentials.
	runtime.LockOSThread()
	var ro, rw, hide []string
	noNet := false
	chdir := ""
	i := 0
	for ; i < len(args); i++ {
		switch args[i] {
		case "--ro", "--rw", "--hide", "--chdir":
			if i+1 >= len(args) {
				fmt.Fprintf(stderr, "sandbox-landlock: %s needs a value\n", args[i])
				return 125
			}
			v := args[i+1]
			switch args[i] {
			case "--ro":
				ro = append(ro, v)
			case "--rw":
				rw = append(rw, v)
			case "--hide":
				hide = append(hide, v)
			case "--chdir":
				chdir = v
			}
			i++
		case "--no-net":
			noNet = true
		case "--":
			i++
			goto done
		default:
			fmt.Fprintf(stderr, "sandbox-landlock: unknown flag %q\n", args[i])
			return 125
		}
	}
done:
	cmdArgs := args[i:]
	if len(cmdArgs) == 0 {
		fmt.Fprintln(stderr, "sandbox-landlock: missing command after --")
		return 125
	}
	if err := applyLandlock(ro, rw, hide, noNet); err != nil {
		fmt.Fprintln(stderr, "sandbox-landlock:", err)
		return 126
	}
	if chdir != "" {
		if err := os.Chdir(chdir); err != nil {
			fmt.Fprintln(stderr, "sandbox-landlock:", err)
			return 126
		}
	}
	bin := cmdArgs[0]
	if !strings.Contains(bin, "/") {
		p, err := exec.LookPath(bin)
		if err != nil {
			fmt.Fprintln(stderr, "sandbox-landlock:", err)
			return 127
		}
		bin = p
	}
	err := syscall.Exec(bin, cmdArgs, os.Environ())
	fmt.Fprintln(stderr, "sandbox-landlock: exec:", err)
	return 127
}

func applyLandlock(ro, rw, hide []string, noNet bool) error {
	abi := landlockABI()
	if abi < 1 {
		return fmt.Errorf("landlock is not supported by this kernel")
	}
	handled := llHandled(abi)
	attr := unix.LandlockRulesetAttr{Access_fs: handled}
	if noNet && abi >= 4 {
		attr.Access_net = unix.LANDLOCK_ACCESS_NET_BIND_TCP | unix.LANDLOCK_ACCESS_NET_CONNECT_TCP
	}
	fd, _, errno := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET, uintptr(unsafe.Pointer(&attr)), unsafe.Sizeof(attr), 0)
	if errno != 0 {
		return fmt.Errorf("landlock_create_ruleset: %w", errno)
	}
	defer unix.Close(int(fd))
	add := func(path string, access uint64) error {
		f, err := unix.Open(path, unix.O_PATH|unix.O_CLOEXEC, 0)
		if err != nil {
			return nil // missing optional path
		}
		defer unix.Close(f)
		var st unix.Stat_t
		if err := unix.Fstat(f, &st); err != nil {
			return nil
		}
		access &= handled
		if st.Mode&unix.S_IFMT != unix.S_IFDIR {
			access &= llFileOnly
		}
		rule := unix.LandlockPathBeneathAttr{Allowed_access: access, Parent_fd: int32(f)}
		_, _, e := unix.Syscall6(unix.SYS_LANDLOCK_ADD_RULE, fd, unix.LANDLOCK_RULE_PATH_BENEATH, uintptr(unsafe.Pointer(&rule)), 0, 0, 0)
		if e != 0 {
			return fmt.Errorf("landlock_add_rule %s: %w", path, e)
		}
		return nil
	}
	for _, r := range readRootsExcept(hide) {
		if err := add(r, llRead); err != nil {
			return err
		}
	}
	devRW := handled &^ (unix.LANDLOCK_ACCESS_FS_MAKE_BLOCK | unix.LANDLOCK_ACCESS_FS_MAKE_CHAR)
	for _, p := range []string{"/tmp", "/var/tmp", "/dev", "/proc"} {
		if err := add(p, devRW); err != nil {
			return err
		}
	}
	for _, p := range ro {
		if err := add(p, llRead); err != nil {
			return err
		}
	}
	for _, p := range rw {
		if err := add(p, devRW); err != nil {
			return err
		}
	}
	if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
		return fmt.Errorf("no_new_privs: %w", err)
	}
	if _, _, e := unix.Syscall(unix.SYS_LANDLOCK_RESTRICT_SELF, fd, 0, 0); e != 0 {
		return fmt.Errorf("landlock_restrict_self: %w", e)
	}
	return nil
}
