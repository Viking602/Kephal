package app

import (
	"errors"
	"strings"
	"testing"

	"kephal/internal/domain"
)

func TestCheckDAGNestingDepth(t *testing.T) {
	// sweep (1) -> fix lane (2) -> unit check (3) is a real supervisor chain and must start.
	for _, d := range []int{0, 1, 2, 3, maxDAGNestingDepth} {
		if err := checkDAGNestingDepth(d); err != nil {
			t.Fatalf("depth %d: unexpected error %v", d, err)
		}
	}
	err := checkDAGNestingDepth(maxDAGNestingDepth + 1)
	if !errors.Is(err, domain.ErrInvalid) || !strings.Contains(err.Error(), "depth 5 exceeds the maximum of 4") {
		t.Fatalf("depth %d: err = %v, want ErrInvalid naming depth and limit", maxDAGNestingDepth+1, err)
	}
}

func TestDAGStartRunRejectsTooDeepNesting(t *testing.T) {
	ctx, application := newDAGResumeTestApp(t)
	_, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: twoNodeResumeWorkflow(), Cwd: t.TempDir(), Goal: "g", Depth: maxDAGNestingDepth + 1})
	if !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("StartRun(depth %d) err = %v, want ErrInvalid", maxDAGNestingDepth+1, err)
	}
}
