package app

import (
	"fmt"

	"kephal/internal/domain"
)

// maxDAGNestingDepth bounds how deep DAG runs may start other DAG runs
// (a run started from a shell is depth 1; each `kephal flow run` from a node adds 1).
// It stops runaway recursion while allowing a supervisor chain such as
// sweep -> fix lane -> unit check.
const maxDAGNestingDepth = 4

func checkDAGNestingDepth(depth int) error {
	if depth > maxDAGNestingDepth {
		return fmt.Errorf("%w: DAG nesting depth %d exceeds the maximum of %d", domain.ErrInvalid, depth, maxDAGNestingDepth)
	}
	return nil
}
