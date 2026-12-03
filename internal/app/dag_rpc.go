package app

import (
	"context"
	"strings"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

type DAGWorkflow = tern.DAGWorkflow
type DAGNode = tern.DAGNode
type DAGEdge = tern.DAGEdge
type DAGNodePlugin = tern.NodePlugin
type DAGNodeProperty = tern.NodeProperty
type DAGNodeMount = tern.NodeMount
type DAGNodeSandbox = tern.NodeSandbox
type DAGNodeRunner = tern.NodeRunner
type DAGWorkflowMeta = tern.WorkflowMeta

type DAGStudioParams struct {
	TemplateID string `json:"template_id,omitempty"`
}

type DAGDeleteParams struct {
	ID string `json:"id"`
}

type DAGStudioState struct {
	Workflow  DAGWorkflow       `json:"workflow"`
	Workflows []DAGWorkflowMeta `json:"workflows"`
	Nodes     []DAGNodePlugin   `json:"nodes"`
}

type DAGPluginSaveResult struct {
	Node  DAGNodePlugin   `json:"node"`
	Nodes []DAGNodePlugin `json:"nodes"`
}

type DAGLaunchNodeParams struct {
	ProjectID string                 `json:"project_id,omitempty"`
	Title     string                 `json:"title"`
	Colors    terminal.DefaultColors `json:"colors,omitzero"`
	Kind      string                 `json:"kind"`
	Runner    string                 `json:"runner"`
	Sandbox   string                 `json:"sandbox"`
	Desc      string                 `json:"desc"`
	Prompt    string                 `json:"prompt"`
}

type DAGLaunchNodeResult = tern.LaunchNodeResult

func (a *App) dagRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.tern == nil {
		return nil, domain.ErrInvalid
	}
	switch req.Method {
	case "dag.studio.get":
		var p DAGStudioParams
		if len(req.Params) > 0 {
			var err error
			p, err = params[DAGStudioParams](req)
			if err != nil {
				return nil, err
			}
		}
		return DAGStudioState{
			Workflow:  a.tern.LoadWorkflow(p.TemplateID),
			Workflows: a.tern.ListWorkflows(),
			Nodes:     a.tern.ListNodePlugins(),
		}, nil

	case "dag.workflow.save":
		wf, err := params[DAGWorkflow](req)
		if err != nil {
			return nil, err
		}
		saved, list, err := a.tern.SaveWorkflow(wf)
		if err != nil {
			return nil, err
		}
		return DAGStudioState{
			Workflow:  saved,
			Workflows: list,
			Nodes:     a.tern.ListNodePlugins(),
		}, nil

	case "dag.workflow.delete":
		p, err := params[DAGDeleteParams](req)
		if err != nil {
			return nil, err
		}
		wf, list := a.tern.DeleteWorkflow(p.ID)
		return DAGStudioState{
			Workflow:  wf,
			Workflows: list,
			Nodes:     a.tern.ListNodePlugins(),
		}, nil

	case "dag.plugin.save":
		np, err := params[DAGNodePlugin](req)
		if err != nil {
			return nil, err
		}
		saved, err := a.tern.SaveNodePlugin(np)
		if err != nil {
			return nil, err
		}
		return DAGPluginSaveResult{
			Node:  saved,
			Nodes: a.tern.ListNodePlugins(),
		}, nil

	case "dag.plugin.delete":
		p, err := params[DAGDeleteParams](req)
		if err != nil {
			return nil, err
		}
		return DAGPluginSaveResult{
			Nodes: a.tern.DeleteNodePlugin(p.ID),
		}, nil

	case "dag.node.launch":
		p, err := params[DAGLaunchNodeParams](req)
		if err != nil {
			return nil, err
		}
		var cwd string
		if strings.TrimSpace(p.ProjectID) != "" {
			if proj, perr := a.projectByID(ctx, p.ProjectID); perr == nil {
				cwd = proj.Path
			}
		}
		return a.tern.LaunchDAGNode(ctx, tern.LaunchNodeParams{
			Title:   p.Title,
			Colors:  p.Colors,
			Cwd:     cwd,
			Kind:    p.Kind,
			Runner:  p.Runner,
			Sandbox: p.Sandbox,
			Desc:    p.Desc,
			Prompt:  p.Prompt,
		}), nil

	default:
		return nil, domain.ErrInvalid
	}
}
