package tools

import (
	"context"
	"errors"

	"github.com/MoeForge/moego/json"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"vortex/internal/app"
	"vortex/internal/cua"
	"vortex/internal/domain"
	"vortex/internal/ipc"
)

type computerListToolsInput struct {
	Names []string `json:"names,omitempty" jsonschema:"Optional list of tool names to retrieve schemas for"`
}

type computerCallToolInput struct {
	Name string         `json:"name" jsonschema:"Tool name from list_tools"`
	Args map[string]any `json:"args,omitempty" jsonschema:"Arguments object for the selected tool"`
}

// ServeComputer runs the host-managed computer MCP server over stdio,
// exposing only progressive-disclosure `list_tools` and `call_tool` and bridging
// calls over local IPC to the Vortex daemon's CUA facade.
func ServeComputer(ctx context.Context, client ipc.Client, token, threadID string) error {
	if len(token) < 40 || len(token) > 128 {
		return errors.New(domain.BuiltinComputerMCPID + " MCP server requires a live Kephal session grant")
	}
	server := mcp.NewServer(&mcp.Implementation{Name: domain.BuiltinComputerMCPID, Version: "0.1.0"}, nil)

	mcp.AddTool(server, &mcp.Tool{
		Name:        "list_tools",
		Description: cua.ListToolsDescription,
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in computerListToolsInput) (*mcp.CallToolResult, any, error) {
		var body json.RawMessage
		err := client.Call(ctx, "computer.list_tools", "", app.ComputerListToolsParams{
			Token:    token,
			ThreadID: threadID,
			Names:    in.Names,
		}, &body)
		if err != nil {
			return &mcp.CallToolResult{
				IsError: true,
				Content: []mcp.Content{&mcp.TextContent{Text: cua.MarshalJSONString(map[string]any{
					"ok": false, "errorCode": "IPC_ERROR", "message": err.Error(),
				})}},
			}, nil, nil
		}
		return &mcp.CallToolResult{
			Content: []mcp.Content{&mcp.TextContent{Text: string(body)}},
		}, nil, nil
	})

	mcp.AddTool(server, &mcp.Tool{
		Name:        "call_tool",
		Description: cua.CallToolDescription,
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in computerCallToolInput) (*mcp.CallToolResult, any, error) {
		var resp cua.CallResult
		err := client.Call(ctx, "computer.call_tool", "", app.ComputerCallToolParams{
			Token:    token,
			ThreadID: threadID,
			Name:     in.Name,
			Args:     in.Args,
		}, &resp)
		if err != nil {
			return &mcp.CallToolResult{
				IsError: true,
				Content: []mcp.Content{&mcp.TextContent{Text: cua.MarshalJSONString(map[string]any{
					"ok": false, "errorCode": "IPC_ERROR", "message": err.Error(),
				})}},
			}, nil, nil
		}
		return &mcp.CallToolResult{
			IsError: resp.IsError,
			Content: []mcp.Content{&mcp.TextContent{Text: cua.MarshalJSONString(resp.Payload)}},
		}, nil, nil
	})

	return server.Run(ctx, &mcp.StdioTransport{})
}
