package platform

import (
	"testing"
	"time"
)

func TestSingleInstanceLockIsolationAndActivate(t *testing.T) {
	releaseDir := t.TempDir()
	devDir := t.TempDir()

	// 1. First instance of Release acquires lock.
	relGuard, ok, err := AcquireSingleInstance(releaseDir)
	if err != nil || !ok {
		t.Fatalf("expected Release primary lock, ok=%v err=%v", ok, err)
	}
	defer relGuard.Close()

	activated := make(chan struct{}, 1)
	relGuard.SetWindow(0, func() {
		select {
		case activated <- struct{}{}:
		default:
		}
	})

	// 2. Second instance of Release is rejected and activates the primary instance.
	relSecond, ok2, err := AcquireSingleInstance(releaseDir)
	if err != nil || ok2 || relSecond != nil {
		t.Fatalf("expected second Release instance blocked, guard=%v ok=%v err=%v", relSecond, ok2, err)
	}
	if !ActivateExistingInstance(releaseDir) {
		t.Fatal("expected ActivateExistingInstance to reach primary Release instance")
	}
	select {
	case <-activated:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for activation callback on primary instance")
	}

	// 3. DEV edition with its own dataDir acquires independently while Release runs.
	devGuard, okDev, err := AcquireSingleInstance(devDir)
	if err != nil || !okDev {
		t.Fatalf("expected DEV edition to coexist with Release, ok=%v err=%v", okDev, err)
	}
	defer devGuard.Close()

	// 4. Closing Release allows a new Release instance to acquire immediately.
	relGuard.Close()
	relReacquired, okRe, err := AcquireSingleInstance(releaseDir)
	if err != nil || !okRe {
		t.Fatalf("expected Release lock re-acquirable after Close, ok=%v err=%v", okRe, err)
	}
	relReacquired.Close()
}
