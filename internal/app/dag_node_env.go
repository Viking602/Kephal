package app

import (
	"strconv"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// dagNodeProcessEnv is the DAG identity environment exported to every node
// process (shell commands and agent CLIs alike), so project hooks the process
// spawns can tell which run / flow / node / attempt is acting and in which role
// (extra.agent_type). Normal sessions never receive these variables.
func dagNodeProcessEnv(attempt nodeAttemptSpec) []domain.EnvVar {
	extra := "{}"
	if len(attempt.Node.Extra) > 0 {
		if raw, err := json.Marshal(attempt.Node.Extra); err == nil {
			extra = string(raw)
		}
	}
	return []domain.EnvVar{
		{Key: "KEPHAL_DAG_RUN_ID", Value: attempt.DAGRunID},
		{Key: "KEPHAL_DAG_FLOW_ID", Value: attempt.Workflow.Workflow.ID},
		{Key: "KEPHAL_DAG_NODE_ID", Value: attempt.Node.ID},
		{Key: "KEPHAL_DAG_ATTEMPT", Value: strconv.Itoa(attempt.Attempt)},
		{Key: "KEPHAL_DAG_ITERATION", Value: strconv.Itoa(attempt.Iteration)},
		{Key: "KEPHAL_DAG_EXTRA_JSON", Value: extra},
		{Key: "KEPHAL_RUN_DIR", Value: attempt.RunDir},
		{Key: "KEPHAL_ARTIFACTS_DIR", Value: attempt.ArtifactsDir},
		{Key: "KEPHAL_DAG_DEPTH", Value: strconv.Itoa(attempt.Depth)},
	}
}
