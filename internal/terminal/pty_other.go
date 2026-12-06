//go:build !darwin && !linux && !windows

package terminal

import "errors"

func startPTY(Options, Size, string) (ptyProcess, error) { return nil, errors.ErrUnsupported }
