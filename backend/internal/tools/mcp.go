package tools

import (
	"context"
	stdjson "encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
)

const workspaceMCPInstructions = `Kephal workspace, cross-agent subagent delegation & interactive user-prompt tools:
- Use ask_user whenever you need to ask the user clarifying questions, confirm design decisions, or present single-select / multi-select choices. Kephal renders ask_user as its native interactive question card and returns the user's structured answers. Prefer ask_user over printing plain-text numbered [1]/[2]/[3] option lists whenever a runtime-native ask tool is unavailable or fails in headless mode.
- Use list_agents, delegate_task, subagent_wait, subagent_status, subagent_followup, and subagent_cancel to launch and coordinate cross-agent subagents (codex, claude, agy, pi, dim) with an explicit model (ID or display name such as "Astra 6.2") and thinking effort (low, medium, high, xhigh, max, ultra).
- When the user @-mentions an agent (e.g. '@codex', '@claude', '@agy', '@pi', '@dim', '@agent/model:effort', or '@agent(model, effort)'), delegate the requested subtask via delegate_task.
- When sibling sessions share the same project directory, use thread_list, session_claim_files, session_release_files, message_send, and session_messages to coordinate bilaterally without overwriting files.`

func Serve(ctx context.Context, client ipc.Client, token string) error {
	if len(token) < 40 || len(token) > 128 {
		return errors.New(domain.BuiltinWorkspaceMCPID + " MCP server requires a live Kephal session grant")
	}
	server := newWorkspaceMCPServer(ctx, client, token)
	return server.Run(ctx, &mcp.StdioTransport{})
}

func newWorkspaceMCPServer(ctx context.Context, client ipc.Client, token string) *mcp.Server {
	dagCtx := fetchDAGNodeToolContext(ctx, client, token)
	caps := &mcp.ServerCapabilities{
		Tools: &mcp.ToolCapabilities{},
	}
	instructions := workspaceMCPInstructions
	if !dagCtx.Bound {
		caps.AddExtension(MCPTasksExtensionID, map[string]any{})
		instructions += "\n" + externalMCPInstructions
	}
	server := mcp.NewServer(
		&mcp.Implementation{Name: domain.BuiltinWorkspaceMCPID, Version: "0.1.0"},
		&mcp.ServerOptions{
			Instructions: instructions,
			Capabilities: caps,
		},
	)
	if dagCtx.Bound {
		addDAGNodeResultTool(server, client, token, dagCtx.Outputs)
		if dagCtx.AllowAskUser {
			addAskUserTool(server, client, token)
		}
		if dagCtx.AllowSubagents {
			addSubagentTools(server, client, token)
		}
	} else {
		addAskUserTool(server, client, token)
		addSubagentTools(server, client, token)
		wd, _ := os.Getwd()
		extState := &externalMCPState{
			client: client,
			opts: ExternalMCPOptions{
				Cwd:                wd,
				CallerThreadID:     strings.TrimSpace(os.Getenv(agent.ThreadIDEnv)),
				DefaultWaitTimeout: defaultExternalWaitTimeout,
				ProgressInterval:   defaultExternalProgressInt,
			},
			dynamicTools: map[string]dynamicToolSpec{},
		}
		registerExternalGenericTools(server, extState)
		registerExternalTasksExtension(server, extState)
	}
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
	addPluginTools(ctx, server, client, token)
	return server
}

func fetchDAGNodeToolContext(ctx context.Context, client ipc.Client, token string) app.DAGNodeToolContext {
	qCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	var res app.DAGNodeToolContext
	if err := client.Call(qCtx, "tool.dag_node_context", "", app.ToolParams{Token: token}, &res); err != nil {
		return app.DAGNodeToolContext{}
	}
	return res
}

type dagNodeResultInput struct {
	Ports     []string `json:"ports" jsonschema:"Selected output port(s) from the current node's declared outputs"`
	Summary   string   `json:"summary" jsonschema:"Concise summary of the node's conclusion (<= 1000 chars)"`
	Artifacts []string `json:"artifacts,omitempty" jsonschema:"Optional relative paths to produced artifact files"`
}

func addDAGNodeResultTool(server *mcp.Server, client ipc.Client, token string, outputs []string) {
	desc := "Report the final selected output port(s), concise summary (<= 1000 chars), and optional artifact file paths for the current workflow node."
	if len(outputs) > 0 {
		desc += fmt.Sprintf(" Valid output ports: %s.", strings.Join(outputs, ", "))
	}
	mcp.AddTool(server, &mcp.Tool{
		Name:        "dag_node_result",
		Description: desc,
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in dagNodeResultInput) (*mcp.CallToolResult, any, error) {
		var res app.DAGNodeResultReport
		if err := client.Call(ctx, "tool.dag_node_result", "", app.ToolParams{
			Token:     token,
			Ports:     in.Ports,
			Text:      in.Summary,
			Artifacts: in.Artifacts,
		}, &res); err != nil {
			return &mcp.CallToolResult{
				IsError: true,
				Content: []mcp.Content{&mcp.TextContent{Text: err.Error()}},
			}, nil, nil
		}
		body, err := json.Marshal(res)
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: string(body)}}}, nil, nil
	})
}

func addPluginTools(ctx context.Context, server *mcp.Server, client ipc.Client, token string) {
	listCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	var specs []domain.PluginToolSpec
	if err := client.Call(listCtx, "tool.plugin_tools", "", app.ToolParams{Token: token}, &specs); err != nil || len(specs) == 0 {
		return
	}
	seen := make(map[string]bool, len(specs))
	for _, specItem := range specs {
		spec := specItem
		name := strings.TrimSpace(spec.Name)
		if name == "" {
			continue
		}
		mcpName := "plugin_" + name
		if seen[mcpName] {
			continue
		}
		seen[mcpName] = true
		desc := strings.TrimSpace(spec.Description)
		if desc == "" {
			desc = fmt.Sprintf("Tool %s contributed by moejs plugin %s", name, spec.PluginName)
		}
		schema := stdjson.RawMessage(`{"type":"object"}`)
		if s := strings.TrimSpace(spec.InputSchema); s != "" && stdjson.Valid([]byte(s)) {
			schema = stdjson.RawMessage(s)
		}
		server.AddTool(&mcp.Tool{
			Name:        mcpName,
			Description: desc,
			InputSchema: schema,
			Annotations: &mcp.ToolAnnotations{ReadOnlyHint: spec.ReadOnly},
		}, func(callCtx context.Context, req *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
			var rawArgs json.RawMessage
			if req != nil && req.Params != nil && len(req.Params.Arguments) > 0 {
				rawArgs = json.RawMessage(req.Params.Arguments)
			}
			var body json.RawMessage
			if err := client.Call(callCtx, "tool.plugin_call", "", app.ToolParams{
				Token:    token,
				Target:   spec.PluginID,
				Name:     spec.Name,
				ToolArgs: rawArgs,
			}, &body); err != nil {
				return &mcp.CallToolResult{
					IsError: true,
					Content: []mcp.Content{&mcp.TextContent{Text: err.Error()}},
				}, nil
			}
			return &mcp.CallToolResult{
				Content: []mcp.Content{&mcp.TextContent{Text: string(body)}},
			}, nil
		})
	}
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
	Questions []askUserQuestionInput `json:"questions" jsonschema:"One to six structured questions to present in Kephal's interactive question card"`
}

func addAskUserTool(server *mcp.Server, client ipc.Client, token string) {
	mcp.AddTool(server, &mcp.Tool{
		Name:        "ask_user",
		Description: "Ask the user one or more structured questions in Kephal's interactive question card (supports single-select, multi-select, and custom free-text answers) and wait for their reply. Use this instead of printing numbered [1]/[2]/[3] choices in plain text.",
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

type listAgentsInput struct {
	Agent   string `json:"agent,omitempty" jsonschema:"Optional runtime agent ID or alias to filter (e.g. codex, claude, agy, pi, dim)"`
	Refresh bool   `json:"refresh,omitempty" jsonschema:"Force a live CLI probe instead of using cached model catalogs"`
}

type delegateTaskInput struct {
	Agent          string `json:"agent,omitempty" jsonschema:"Target coding agent runtime: codex, claude, agy, pi, or dim (defaults to the current session agent)"`
	Model          string `json:"model,omitempty" jsonschema:"Model ID or display name (e.g. 'Astra 6.2', 'gpt-6.2-astra', 'claude-opus-4-6', 'gemini-2.5-pro')"`
	Effort         string `json:"effort,omitempty" jsonschema:"Thinking / reasoning depth: low, medium, high, xhigh, max, or ultra"`
	ServiceTier    string `json:"service_tier,omitempty" jsonschema:"Optional inference speed tier (e.g. default, fast, ultrafast)"`
	Title          string `json:"title,omitempty" jsonschema:"Short task label shown in the Kephal subagent card"`
	Prompt         string `json:"prompt" jsonschema:"Complete, self-contained instructions for the subagent"`
	ReadOnly       *bool  `json:"read_only,omitempty" jsonschema:"Set true for read-only reviews, audits, and exploration without modifying files"`
	Mode           string `json:"mode,omitempty" jsonschema:"Optional access mode hint: readonly or write"`
	Workdir        string `json:"workdir,omitempty" jsonschema:"Optional subdirectory path relative to the current workspace"`
	Background     bool   `json:"background,omitempty" jsonschema:"Run asynchronously and return immediately with subagent_id (wait later with subagent_wait)"`
	TimeoutSeconds int    `json:"timeout_seconds,omitempty" jsonschema:"Synchronous wait timeout in seconds (default 120, max 150)"`
}

type subagentWaitInput struct {
	SubagentID     string   `json:"subagent_id,omitempty" jsonschema:"Single subagent ID returned by delegate_task"`
	SubagentIDs    []string `json:"subagent_ids,omitempty" jsonschema:"List of subagent IDs to wait for"`
	WaitAll        *bool    `json:"wait_all,omitempty" jsonschema:"When true (default), wait for all listed subagents; when false, return as soon as any one finishes"`
	TimeoutSeconds int      `json:"timeout_seconds,omitempty" jsonschema:"Maximum wait duration in seconds (default 120, max 150)"`
}

type subagentStatusInput struct {
	SubagentID string `json:"subagent_id,omitempty" jsonschema:"Optional subagent ID; omit to list all subagents spawned in this session"`
}

type subagentFollowupInput struct {
	SubagentID     string `json:"subagent_id" jsonschema:"Existing subagent ID to continue"`
	Prompt         string `json:"prompt" jsonschema:"Follow-up instructions or question for the subagent"`
	Effort         string `json:"effort,omitempty" jsonschema:"Optional thinking depth override for this follow-up turn"`
	Background     bool   `json:"background,omitempty" jsonschema:"Run follow-up asynchronously and return immediately"`
	TimeoutSeconds int    `json:"timeout_seconds,omitempty" jsonschema:"Synchronous wait timeout in seconds (default 120, max 150)"`
}

type subagentCancelInput struct {
	SubagentID string `json:"subagent_id" jsonschema:"Subagent ID to cancel"`
}

func clampSubagentTotalTimeout(seconds int) time.Duration {
	if seconds <= 0 {
		return 120 * time.Second
	}
	if seconds < 5 {
		return 5 * time.Second
	}
	if seconds > 150 {
		return 150 * time.Second
	}
	return time.Duration(seconds) * time.Second
}

func cancelSubagentBestEffort(client ipc.Client, token, subagentID string) {
	if strings.TrimSpace(subagentID) == "" {
		return
	}
	cancelCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = client.Call(cancelCtx, "tool.subagent_cancel", "", app.ToolParams{
		Token: token,
		ID:    subagentID,
	}, nil)
}

func pollSubagentResult(ctx context.Context, client ipc.Client, token string, res app.SubagentResult, deadline time.Time) (app.SubagentResult, error) {
	for res.Status == "running" {
		if err := ctx.Err(); err != nil {
			cancelSubagentBestEffort(client, token, res.SubagentID)
			return app.SubagentResult{}, err
		}
		rem := time.Until(deadline)
		if rem <= 0 {
			break
		}
		waitSec := int(rem / time.Second)
		if rem%time.Second > 0 {
			waitSec++
		}
		waitSec = min(25, max(1, waitSec))

		var waitRes app.SubagentWaitResult
		if err := client.Call(ctx, "tool.subagent_wait", "", app.ToolParams{
			Token:       token,
			ID:          res.SubagentID,
			WaitSeconds: waitSec,
		}, &waitRes); err != nil {
			if ctx.Err() != nil {
				cancelSubagentBestEffort(client, token, res.SubagentID)
			}
			return app.SubagentResult{}, err
		}
		if len(waitRes.Results) > 0 {
			res = waitRes.Results[0]
		}
	}
	return res, nil
}

func addSubagentTools(server *mcp.Server, client ipc.Client, token string) {
	add(server, client, token, "list_agents",
		"List available Kephal coding agents (codex, claude, agy, pi, dim), their models (IDs, display names, aliases), supported thinking efforts, and defaults.",
		true,
		func(in listAgentsInput) app.ToolParams {
			return app.ToolParams{Agent: in.Agent, Refresh: in.Refresh}
		})

	mcp.AddTool(server, &mcp.Tool{
		Name:        "delegate_task",
		Description: "Launch a specified coding agent (codex, claude, agy, pi, dim) as a Kephal subagent with explicit model (exact ID or display name like 'Astra 6.2') and thinking effort (low, medium, high, xhigh, max, ultra).",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in delegateTaskInput) (*mcp.CallToolResult, any, error) {
		timeout := clampSubagentTotalTimeout(in.TimeoutSeconds)
		deadline := time.Now().Add(timeout)
		// Return subagent_id immediately and block inside pollSubagentResult so
		// cancellation mid-wait can issue subagent_cancel with the known ID.
		waitChunk := -1
		var res app.SubagentResult
		if err := client.Call(ctx, "tool.subagent_start", "", app.ToolParams{
			Token:       token,
			Agent:       in.Agent,
			Model:       in.Model,
			Effort:      in.Effort,
			ServiceTier: in.ServiceTier,
			Name:        in.Title,
			Text:        in.Prompt,
			ReadOnly:    in.ReadOnly,
			Mode:        in.Mode,
			Workdir:     in.Workdir,
			Background:  in.Background,
			WaitSeconds: waitChunk,
		}, &res); err != nil {
			return nil, nil, err
		}
		if !in.Background && res.Status == "running" {
			var err error
			res, err = pollSubagentResult(ctx, client, token, res, deadline)
			if err != nil {
				return nil, nil, err
			}
		}
		body, err := json.Marshal(res)
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: string(body)}}}, nil, nil
	})

	mcp.AddTool(server, &mcp.Tool{
		Name:        "subagent_wait",
		Description: "Wait for one or more background or timed-out delegated subagents to complete and return their results.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in subagentWaitInput) (*mcp.CallToolResult, any, error) {
		timeout := clampSubagentTotalTimeout(in.TimeoutSeconds)
		deadline := time.Now().Add(timeout)
		var res app.SubagentWaitResult
		for {
			if err := ctx.Err(); err != nil {
				return nil, nil, err
			}
			rem := time.Until(deadline)
			waitSec := 0
			if rem > 0 {
				waitSec = int(rem / time.Second)
				if rem%time.Second > 0 {
					waitSec++
				}
				waitSec = min(25, max(1, waitSec))
			}
			var next app.SubagentWaitResult
			if err := client.Call(ctx, "tool.subagent_wait", "", app.ToolParams{
				Token:       token,
				ID:          in.SubagentID,
				IDs:         in.SubagentIDs,
				WaitAll:     in.WaitAll,
				WaitSeconds: waitSec,
			}, &next); err != nil {
				return nil, nil, err
			}
			res = next
			if res.Done || time.Until(deadline) <= 0 {
				break
			}
		}
		body, err := json.Marshal(res)
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: string(body)}}}, nil, nil
	})

	add(server, client, token, "subagent_status",
		"Check status, recent tool steps, and output for one delegated subagent (pass subagent_id) or list all subagents in this session.",
		true,
		func(in subagentStatusInput) app.ToolParams {
			return app.ToolParams{ID: in.SubagentID}
		})

	mcp.AddTool(server, &mcp.Tool{
		Name:        "subagent_followup",
		Description: "Send a follow-up prompt to an existing completed/stopped subagent (resuming its session) with an optional thinking effort override.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in subagentFollowupInput) (*mcp.CallToolResult, any, error) {
		timeout := clampSubagentTotalTimeout(in.TimeoutSeconds)
		deadline := time.Now().Add(timeout)
		waitChunk := -1
		var res app.SubagentResult
		if err := client.Call(ctx, "tool.subagent_followup", "", app.ToolParams{
			Token:       token,
			ID:          in.SubagentID,
			Text:        in.Prompt,
			Effort:      in.Effort,
			Background:  in.Background,
			WaitSeconds: waitChunk,
		}, &res); err != nil {
			return nil, nil, err
		}
		if !in.Background && res.Status == "running" {
			var err error
			res, err = pollSubagentResult(ctx, client, token, res, deadline)
			if err != nil {
				return nil, nil, err
			}
		}
		body, err := json.Marshal(res)
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: string(body)}}}, nil, nil
	})

	add(server, client, token, "subagent_cancel",
		"Cancel a currently running delegated subagent.",
		false,
		func(in subagentCancelInput) app.ToolParams {
			return app.ToolParams{ID: in.SubagentID}
		})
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
