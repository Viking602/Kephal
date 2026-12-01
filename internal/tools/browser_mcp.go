package tools

import (
	"context"
	stdjson "encoding/json"
	"errors"

	"github.com/MoeForge/moego/json"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"kephal/internal/app"
	bAgent "kephal/internal/browser/agent"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

type browserListToolsInput struct {
	Names []string `json:"names,omitempty" jsonschema:"Optional list of browser tool names to retrieve schemas for"`
}

type browserCallToolInput struct {
	Name string         `json:"name" jsonschema:"Tool name from list_tools"`
	Args map[string]any `json:"args,omitempty" jsonschema:"Arguments object for the selected browser tool"`
}

// ServeBrowser runs the host-managed browser MCP server over stdio, exposing
// progressive-disclosure `list_tools` and `call_tool` bridged over local IPC to
// Vortex daemon's CEF sidecar browser manager.
func ServeBrowser(ctx context.Context, client ipc.Client, token, threadID string) error {
	if len(token) < 40 || len(token) > 128 {
		return errors.New(domain.BuiltinBrowserMCPID + " MCP server requires a live Kephal session grant")
	}
	server := mcp.NewServer(&mcp.Implementation{Name: domain.BuiltinBrowserMCPID, Version: "0.1.0"}, nil)

	mcp.AddTool(server, &mcp.Tool{
		Name:        "list_tools",
		Description: bAgent.ListToolsDescription,
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in browserListToolsInput) (*mcp.CallToolResult, any, error) {
		var body json.RawMessage
		err := client.Call(ctx, "browser.list_tools", "", app.BrowserListToolsParams{
			Token:    token,
			ThreadID: threadID,
			Names:    in.Names,
		}, &body)
		if err != nil {
			b, _ := stdjson.Marshal(map[string]any{"ok": false, "errorCode": "IPC_ERROR", "message": err.Error()})
			return &mcp.CallToolResult{
				IsError: true,
				Content: []mcp.Content{&mcp.TextContent{Text: string(b)}},
			}, nil, nil
		}
		return &mcp.CallToolResult{
			Content: []mcp.Content{&mcp.TextContent{Text: string(body)}},
		}, nil, nil
	})

	mcp.AddTool(server, &mcp.Tool{
		Name:        "call_tool",
		Description: bAgent.CallToolDescription,
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in browserCallToolInput) (*mcp.CallToolResult, any, error) {
		var resp bAgent.CallResult
		err := client.Call(ctx, "browser.call_tool", "", app.BrowserCallToolParams{
			Token:    token,
			ThreadID: threadID,
			Name:     in.Name,
			Args:     in.Args,
		}, &resp)
		if err != nil {
			b, _ := stdjson.Marshal(map[string]any{"ok": false, "errorCode": "IPC_ERROR", "message": err.Error()})
			return &mcp.CallToolResult{
				IsError: true,
				Content: []mcp.Content{&mcp.TextContent{Text: string(b)}},
			}, nil, nil
		}
		b, _ := stdjson.Marshal(resp.Payload)
		return &mcp.CallToolResult{
			IsError: resp.IsError,
			Content: []mcp.Content{&mcp.TextContent{Text: string(b)}},
		}, nil, nil
	})

	return server.Run(ctx, &mcp.StdioTransport{})
}
