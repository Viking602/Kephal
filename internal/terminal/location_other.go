//go:build !darwin && !linux

package terminal

func probePTYForeground(ptyProcess, bool) (string, bool, string, bool) {
	return "", false, "", false
}
