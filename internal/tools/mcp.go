package tools

import (
	"context"
	"encoding/json"
	"errors"

	"akivli/internal/app"
	"akivli/internal/ipc"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func Serve(ctx context.Context, client ipc.Client, token string) error {
	if len(token) < 40 || len(token) > 128 {
		return errors.New("the MCP server requires a live akivli session grant")
	}
	server := mcp.NewServer(&mcp.Implementation{Name: "akivli", Version: "0.1.0"}, nil)
	add(server, client, token, "thread_list", "List this conversation and the sessions in handoffs you participate in.", true,
		func(struct{}) app.ToolParams { return app.ToolParams{} })
	add(server, client, token, "task_status", "Read a handoff you participate in, including its frozen contract and evidence IDs.", true,
		func(in taskInput) app.ToolParams { return app.ToolParams{ID: in.TaskID} })
	add(server, client, token, "artifact_read", "Read an artifact by ID or by owner session, name, and exact revision.", true,
		func(in artifactInput) app.ToolParams {
			return app.ToolParams{ID: in.ID, TaskID: in.TaskID, Target: in.Owner, Name: in.Name, Revision: in.Revision}
		})
	add(server, client, token, "message_send", "Save a note or clarification in a participant's mailbox. Returns immediately.", false,
		func(in messageInput) app.ToolParams {
			return app.ToolParams{TaskID: in.TaskID, Target: in.Target, Key: in.Key, Text: in.Text}
		})
	add(server, client, token, "artifact_publish", "Publish a named text artifact as an immutable new revision.", false,
		func(in publishInput) app.ToolParams { return app.ToolParams{Name: in.Name, Key: in.Key, Text: in.Text} })
	return server.Run(ctx, &mcp.StdioTransport{})
}

type taskInput struct {
	TaskID string `json:"task_id" jsonschema:"Existing task ID"`
}

type artifactInput struct {
	ID       string `json:"id,omitempty" jsonschema:"Artifact ID"`
	TaskID   string `json:"task_id,omitempty" jsonschema:"Shared task ID for reading another participant's artifact"`
	Owner    string `json:"owner,omitempty" jsonschema:"Owner session ID for a named artifact"`
	Name     string `json:"name,omitempty" jsonschema:"Name used when the artifact was published"`
	Revision int    `json:"revision,omitempty" jsonschema:"Exact named artifact revision"`
}

type messageInput struct {
	TaskID string `json:"task_id"`
	Target string `json:"target_thread_id"`
	Key    string `json:"idempotency_key"`
	Text   string `json:"text"`
}

type publishInput struct {
	Name string `json:"name"`
	Key  string `json:"idempotency_key"`
	Text string `json:"text"`
}

func add[T any](server *mcp.Server, client ipc.Client, token, name, description string, readOnly bool, mapInput func(T) app.ToolParams) {
	mcp.AddTool(server, &mcp.Tool{Name: name, Description: description, Annotations: &mcp.ToolAnnotations{ReadOnlyHint: readOnly}},
		func(ctx context.Context, _ *mcp.CallToolRequest, in T) (*mcp.CallToolResult, any, error) {
			p := mapInput(in)
			p.Token = token
			var body json.RawMessage
			if err := client.Call(ctx, "tool."+name, "", p, &body); err != nil {
				return nil, nil, err
			}
			return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: string(body)}}}, nil, nil
		})
}
