package app

import (
	"strconv"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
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
		{Key: agent.DAGRunIDEnv, Value: attempt.DAGRunID},
		{Key: agent.DAGFlowIDEnv, Value: attempt.Workflow.Workflow.ID},
		{Key: agent.DAGNodeIDEnv, Value: attempt.Node.ID},
		{Key: agent.DAGAttemptEnv, Value: strconv.Itoa(attempt.Attempt)},
		{Key: agent.DAGIterationEnv, Value: strconv.Itoa(attempt.Iteration)},
		{Key: agent.DAGExtraJSONEnv, Value: extra},
		{Key: agent.RunDirEnv, Value: attempt.RunDir},
		{Key: agent.ArtifactsDirEnv, Value: attempt.ArtifactsDir},
		{Key: agent.DAGDepthEnv, Value: strconv.Itoa(attempt.Depth)},
	}
}
