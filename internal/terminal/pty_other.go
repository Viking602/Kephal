//go:build !darwin && !linux && !windows

package terminal

import "errors"

func startPTY(Options, Size) (ptyProcess, error) { return nil, errors.ErrUnsupported }
