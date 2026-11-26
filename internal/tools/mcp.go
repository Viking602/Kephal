package tools

import (
	"context"
	"errors"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"vortex/internal/app"
	"vortex/internal/ipc"
)

const vortexMCPInstructions = `Vortex workspace & interactive user-prompt tools:
- Use ask_user whenever you need to ask the user clarifying questions, confirm design decisions, or present single-select / multi-select choices. Vortex renders ask_user as its native interactive question card and returns the user's structured answers. Prefer ask_user over printing plain-text numbered [1]/[2]/[3] option lists whenever a runtime-native ask tool is unavailable or fails in headless mode.
- When sibling sessions share the same project directory, use thread_list, session_claim_files, session_release_files, message_send, and session_messages to coordinate bilaterally without overwriting files.`

func Serve(ctx context.Context, client ipc.Client, token string) error {
	if len(token) < 40 || len(token) > 128 {
		return errors.New("the MCP server requires a live vortex session grant")
	}
	server := mcp.NewServer(
		&mcp.Implementation{Name: "vortex", Version: "0.1.0"},
		&mcp.ServerOptions{Instructions: vortexMCPInstructions},
	)
	addAskUserTool(server, client, token)
	add(server, client, token, "thread_list", "List this session, sibling sessions in the same project (including running state and claimed files), and handoff participants.", true,
		func(struct{}) app.ToolParams { return app.ToolParams{} })
	add(server, client, token, "session_claim_files", "Reserve project-relative file or directory paths before editing in a shared project directory so concurrent sibling sessions do not overwrite each other. Returns conflicts with the owner session if another active session holds an overlapping path.", false,
		func(in claimFilesInput) app.ToolParams {
			return app.ToolParams{Paths: in.Paths, Note: in.Note}
		})
	add(server, client, token, "session_release_files", "Release previously claimed file or directory paths (omit paths to release all claims held by this session).", false,
		func(in releaseFilesInput) app.ToolParams {
			return app.ToolParams{Paths: in.Paths}
		})
	add(server, client, token, "message_send", "Send a direct message to a sibling session in the same project (omit task_id) or to a task handoff participant (set task_id). Set wake=true to wake an idle sibling session when you need an immediate reply.", false,
		func(in messageInput) app.ToolParams {
			return app.ToolParams{TaskID: in.TaskID, Target: in.Target, Key: in.Key, Text: in.Text, Wake: in.Wake}
		})
	add(server, client, token, "session_messages", "Read unread messages or bilateral conversation history with sibling sessions in the same project. Optionally set wait_seconds (1-25) to wait for a peer reply.", true,
		func(in sessionMessagesInput) app.ToolParams {
			return app.ToolParams{Target: in.PeerThreadID, UnreadOnly: in.UnreadOnly, WaitSeconds: in.WaitSeconds}
		})
	add(server, client, token, "task_status", "Read a handoff you participate in, including its frozen contract and evidence IDs.", true,
		func(in taskInput) app.ToolParams { return app.ToolParams{ID: in.TaskID} })
	add(server, client, token, "artifact_read", "Read an artifact by ID or by owner session, name, and exact revision.", true,
		func(in artifactInput) app.ToolParams {
			return app.ToolParams{ID: in.ID, TaskID: in.TaskID, Target: in.Owner, Name: in.Name, Revision: in.Revision}
		})
	add(server, client, token, "artifact_publish", "Publish a named text artifact as an immutable new revision.", false,
		func(in publishInput) app.ToolParams { return app.ToolParams{Name: in.Name, Key: in.Key, Text: in.Text} })
	return server.Run(ctx, &mcp.StdioTransport{})
}

type askUserOptionInput struct {
	Label       string `json:"label" jsonschema:"Concise choice label displayed on the selectable option button"`
	Description string `json:"description,omitempty" jsonschema:"Optional brief explanation or trade-off shown beneath the label"`
}

type askUserQuestionInput struct {
	ID          string               `json:"id,omitempty" jsonschema:"Optional stable question identifier (defaults to q1, q2, ...)"`
	Header      string               `json:"header,omitempty" jsonschema:"Optional short category badge (e.g. 'Auth', 'Scope', 'Target')"`
	Question    string               `json:"question" jsonschema:"The question text to present to the user"`
	Options     []askUserOptionInput `json:"options,omitempty" jsonschema:"Selectable choices; omit for a free-text input question"`
	MultiSelect bool                 `json:"multi_select,omitempty" jsonschema:"Set true to allow selecting multiple options"`
	AllowCustom *bool                `json:"allow_custom,omitempty" jsonschema:"Allow typing a custom free-text answer in addition to options (default true)"`
	Secret      bool                 `json:"secret,omitempty" jsonschema:"Mask custom text input (for tokens or passwords)"`
}

type askUserInput struct {
	Questions []askUserQuestionInput `json:"questions" jsonschema:"One to six structured questions to present in Vortex's interactive question card"`
}

func addAskUserTool(server *mcp.Server, client ipc.Client, token string) {
	mcp.AddTool(server, &mcp.Tool{
		Name:        "ask_user",
		Description: "Ask the user one or more structured questions in Vortex's interactive question card (supports single-select, multi-select, and custom free-text answers) and wait for their reply. Use this instead of printing numbered [1]/[2]/[3] choices in plain text.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in askUserInput) (*mcp.CallToolResult, any, error) {
		rawQ, err := json.Marshal(in.Questions)
		if err != nil {
			return nil, nil, err
		}
		var res app.AskUserResult
		if err := client.Call(ctx, "tool.ask_user", "", app.ToolParams{
			Token:       token,
			Questions:   rawQ,
			WaitSeconds: 25,
		}, &res); err != nil {
			return nil, nil, err
		}
		approvalID := res.ApprovalID
		for res.Status == "pending" && approvalID != "" {
			if err := ctx.Err(); err != nil {
				cancelCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
				_ = client.Call(cancelCtx, "tool.ask_user_cancel", "", app.ToolParams{
					Token: token,
					ID:    approvalID,
				}, nil)
				cancel()
				return nil, nil, err
			}
			var next app.AskUserResult
			if err := client.Call(ctx, "tool.ask_user_wait", "", app.ToolParams{
				Token:       token,
				ID:          approvalID,
				WaitSeconds: 25,
			}, &next); err != nil {
				if ctx.Err() != nil {
					cancelCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
					_ = client.Call(cancelCtx, "tool.ask_user_cancel", "", app.ToolParams{
						Token: token,
						ID:    approvalID,
					}, nil)
					cancel()
				}
				return nil, nil, err
			}
			res = next
		}
		body, err := json.Marshal(res)
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: string(body)}}}, nil, nil
	})
}

type claimFilesInput struct {
	Paths []string `json:"paths" jsonschema:"Project-relative file or directory paths to claim before editing"`
	Note  string   `json:"note,omitempty" jsonschema:"Short description of what you are changing in these paths"`
}

type releaseFilesInput struct {
	Paths []string `json:"paths,omitempty" jsonschema:"Specific paths to release; omit or pass empty array to release all claims held by this session"`
}

type sessionMessagesInput struct {
	PeerThreadID string `json:"peer_thread_id,omitempty" jsonschema:"Optional sibling session ID to filter messages"`
	UnreadOnly   *bool  `json:"unread_only,omitempty" jsonschema:"When true (default), return only unread incoming messages; when false, return recent bilateral history"`
	WaitSeconds  int    `json:"wait_seconds,omitempty" jsonschema:"Optional long-poll wait (0-25 seconds) for a new incoming reply when unread_only is true"`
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
	TaskID string `json:"task_id,omitempty" jsonschema:"Optional handoff task ID; omit for direct same-project peer messaging"`
	Target string `json:"target_thread_id" jsonschema:"Target sibling session ID"`
	Key    string `json:"idempotency_key,omitempty" jsonschema:"Optional idempotency key (required only when task_id is set)"`
	Text   string `json:"text" jsonschema:"Message or question to send to the peer session"`
	Wake   bool   `json:"wake,omitempty" jsonschema:"When true, wake an idle sibling session (or steer an active one) so it can respond immediately"`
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
