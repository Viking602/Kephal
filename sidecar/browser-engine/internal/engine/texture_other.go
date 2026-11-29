//go:build !windows && !darwin

package engine

const textureFormat = ""
const textureSlots = 0

func newAcceleratedSource() acceleratedSource { return nil }
