//go:build !windows

package keys

func nativeWindowsScan(vk int32) int32 { return vk }
