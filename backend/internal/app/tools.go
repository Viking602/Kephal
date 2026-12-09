package app

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

type toolsState struct {
	mu           sync.RWMutex
	threadTokens map[string]string
	grants       map[string]domain.Run
}

func (a *App) issueTools(r domain.Run) (*agent.ToolAccess, func()) {
	exe, err := os.Executable()
	if err != nil {
		return nil, func() {}
	}
	a.tools.mu.Lock()
	if a.tools.threadTokens == nil {
		a.tools.threadTokens = make(map[string]string)
	}
	if a.tools.grants == nil {
		a.tools.grants = make(map[string]domain.Run)
	}
	token := ""
	if r.ThreadID != "" {
		token = a.tools.threadTokens[r.ThreadID]
	}
	if token == "" {
		token = domain.ID() + domain.ID()
		if r.ThreadID != "" {
			a.tools.threadTokens[r.ThreadID] = token
		}
	}
	a.tools.grants[token] = r
	a.tools.mu.Unlock()
	return &agent.ToolAccess{Executable: exe, DataDir: a.dataDir, Token: token, ThreadID: r.ThreadID}, func() {
		a.tools.mu.Lock()
		if cur, ok := a.tools.grants[token]; ok && cur.ID == r.ID && cur.Epoch == r.Epoch {
			delete(a.tools.grants, token)
		}
		a.tools.mu.Unlock()
	}
}

func (a *App) validateToolGrant(token string) (domain.Run, error) {
	if len(token) < 40 || len(token) > 128 {
		return domain.Run{}, domain.ErrInvalid
	}
	a.tools.mu.RLock()
	bound, ok := a.tools.grants[token]
	a.tools.mu.RUnlock()
	if !ok {
		return domain.Run{}, domain.ErrNotFound
	}
	r, err := a.db.Run(bound.ID)
	if err != nil || r.Epoch != bound.Epoch || (r.State != domain.Running && r.State != domain.Dispatching) || r.InstanceID != bound.InstanceID {
		return domain.Run{}, domain.ErrConflict
	}
	return r, nil
}

func (a *App) hasKnownThreadToken(token string) bool {
	if len(token) < 40 || len(token) > 128 {
		return false
	}
	a.tools.mu.RLock()
	defer a.tools.mu.RUnlock()
	for _, tok := range a.tools.threadTokens {
		if tok == token {
			return true
		}
	}
	return false
}

func (a *App) revokeThreadTokens(threadIDs []string) {
	if len(threadIDs) == 0 {
		return
	}
	a.tools.mu.Lock()
	for _, tid := range threadIDs {
		if tok, ok := a.tools.threadTokens[tid]; ok {
			delete(a.tools.grants, tok)
			delete(a.tools.threadTokens, tid)
		}
	}
	a.tools.mu.Unlock()
}

type ToolParams struct {
	Token, ID, TaskID, Target, Key, Text, Name string
	Revision                                   int
	Paths                                      []string        `json:"Paths,omitempty"`
	Note                                       string          `json:"Note,omitempty"`
	Wake                                       bool            `json:"Wake,omitempty"`
	UnreadOnly                                 *bool           `json:"UnreadOnly,omitempty"`
	WaitSeconds                                int             `json:"WaitSeconds,omitempty"`
	Questions                                  json.RawMessage `json:"Questions,omitempty"`
	ToolArgs                                   json.RawMessage `json:"ToolArgs,omitempty"`
	Agent                                      string          `json:"Agent,omitempty"`
	Model                                      string          `json:"Model,omitempty"`
	Effort                                     string          `json:"Effort,omitempty"`
	ServiceTier                                string          `json:"ServiceTier,omitempty"`
	Mode                                       string          `json:"Mode,omitempty"`
	ReadOnly                                   *bool           `json:"ReadOnly,omitempty"`
	Workdir                                    string          `json:"Workdir,omitempty"`
	Background                                 bool            `json:"Background,omitempty"`
	WaitAll                                    *bool           `json:"WaitAll,omitempty"`
	IDs                                        []string        `json:"IDs,omitempty"`
	Refresh                                    bool            `json:"Refresh,omitempty"`
	Ports                                      []string        `json:"Ports,omitempty"`
	Artifacts                                  []string        `json:"Artifacts,omitempty"`
}

// DAGNodeToolContext describes whether a Kephal Run is bound to an active DAG node attempt.
type DAGNodeToolContext struct {
	Bound          bool     `json:"bound"`
	DAGRunID       string   `json:"dag_run_id,omitempty"`
	NodeID         string   `json:"node_id,omitempty"`
	Attempt        int      `json:"attempt,omitempty"`
	Outputs        []string `json:"outputs,omitempty"`
	AllowSubagents bool     `json:"allow_subagents,omitempty"`
	AllowAskUser   bool     `json:"allow_ask_user,omitempty"`
}

// DAGNodeResultReport confirms a structured port report accepted from a DAG node agent.
type DAGNodeResultReport struct {
	OK        bool     `json:"ok"`
	Ports     []string `json:"ports,omitempty"`
	Summary   string   `json:"summary,omitempty"`
	Artifacts []string `json:"artifacts,omitempty"`
}

type ToolThread struct {
	ID            string   `json:"id"`
	Title         string   `json:"title"`
	Runtime       string   `json:"runtime"`
	ProjectID     string   `json:"project_id"`
	Worktree      string   `json:"worktree,omitempty"`
	IsSelf        bool     `json:"is_self,omitempty"`
	Active        bool     `json:"active"`
	State         string   `json:"state"`
	ClaimedFiles  []string `json:"claimed_files,omitempty"`
	RecentSummary string   `json:"recent_summary,omitempty"`
}

func (a *App) tool(ctx context.Context, req ipc.Request) (any, error) {
	p, err := params[ToolParams](req)
	if err != nil {
		return nil, domain.ErrInvalid
	}
	r, err := a.validateToolGrant(p.Token)
	if err != nil {
		return nil, err
	}
	thread := r.ThreadID
	switch req.Method {
	case "tool.thread_list":
		snap, err := a.db.Snapshot(ctx, thread)
		if err != nil {
			return nil, err
		}
		var selfThread domain.Thread
		for _, t := range snap.Threads {
			if t.ID == thread {
				selfThread = t
				break
			}
		}
		allowed := map[string]bool{thread: true}
		for _, task := range snap.Tasks {
			if inTask(task, thread) {
				for _, participant := range []string{task.SourceThreadID, task.TargetThreadID, task.WorkerThreadID} {
					allowed[participant] = true
				}
			}
		}
		for _, t := range snap.Threads {
			if selfThread.ProjectID != "" && t.ProjectID == selfThread.ProjectID {
				allowed[t.ID] = true
			}
		}
		activeRunByThread := make(map[string]domain.Run, len(snap.Runs))
		latestRunByThread := make(map[string]domain.Run, len(snap.Runs))
		for _, runItem := range snap.Runs {
			if runItem.State == domain.Running || runItem.State == domain.Dispatching || runItem.State == domain.Cancelling {
				activeRunByThread[runItem.ThreadID] = runItem
			}
			prev, has := latestRunByThread[runItem.ThreadID]
			if !has || runItem.CreatedAt.After(prev.CreatedAt) {
				latestRunByThread[runItem.ThreadID] = runItem
			}
		}
		var claimsByThread map[string][]string
		if a.collab != nil && selfThread.Worktree != "" {
			claimsByThread = a.collab.ClaimsByThread(selfThread.Worktree, func(id string) bool {
				return a.isThreadActiveContext(ctx, id)
			})
		}
		out := make([]ToolThread, 0, len(allowed))
		for _, t := range snap.Threads {
			if !allowed[t.ID] {
				continue
			}
			ar, active := activeRunByThread[t.ID]
			state := "idle"
			summary := ""
			if active {
				state = "running"
				summary = truncateRunes(strings.Join(strings.Fields(ar.Input), " "), 120)
			} else if lr, ok := latestRunByThread[t.ID]; ok {
				summary = truncateRunes(strings.Join(strings.Fields(lr.Input), " "), 120)
			}
			var claimed []string
			if claimsByThread != nil {
				claimed = claimsByThread[t.ID]
			}
			out = append(out, ToolThread{
				ID:            t.ID,
				Title:         t.Title,
				Runtime:       t.Runtime,
				ProjectID:     t.ProjectID,
				Worktree:      t.Worktree,
				IsSelf:        t.ID == thread,
				Active:        active,
				State:         state,
				ClaimedFiles:  claimed,
				RecentSummary: summary,
			})
		}
		return out, nil
	case "tool.session_claim_files":
		if a.collab == nil {
			return nil, domain.ErrInvalid
		}
		t, err := a.db.Thread(thread)
		if err != nil {
			return nil, err
		}
		return a.collab.ClaimFiles(t.Worktree, t.ID, t.Title, t.Runtime, p.Paths, p.Note, func(id string) bool {
			return a.isThreadActiveContext(ctx, id)
		})
	case "tool.session_release_files":
		if a.collab == nil {
			return nil, domain.ErrInvalid
		}
		t, err := a.db.Thread(thread)
		if err != nil {
			return nil, err
		}
		return a.collab.ReleaseFiles(t.Worktree, t.ID, p.Paths), nil
	case "tool.session_messages":
		if a.collab == nil {
			return PeerMessagesResult{Messages: []PeerMessage{}}, nil
		}
		unreadOnly := true
		if p.UnreadOnly != nil {
			unreadOnly = *p.UnreadOnly
		}
		if unreadOnly && p.WaitSeconds > 0 {
			wait := time.Duration(p.WaitSeconds) * time.Second
			return a.collab.WaitPeerMessages(ctx, thread, strings.TrimSpace(p.Target), wait), nil
		}
		return a.collab.ReadPeerMessages(thread, strings.TrimSpace(p.Target), unreadOnly), nil
	case "tool.ask_user":
		return a.toolAskUser(ctx, p, r)
	case "tool.ask_user_wait":
		return a.toolAskUserWait(ctx, p, r)
	case "tool.ask_user_cancel":
		return a.toolAskUserCancel(p, r)
	case "tool.list_agents":
		return a.toolListAgents(ctx, p, r)
	case "tool.subagent_start":
		return a.toolSubagentStart(ctx, p, r)
	case "tool.subagent_wait":
		return a.toolSubagentWait(ctx, p, r)
	case "tool.subagent_status":
		return a.toolSubagentStatus(p, r)
	case "tool.subagent_followup":
		return a.toolSubagentFollowup(ctx, p, r)
	case "tool.subagent_cancel":
		return a.toolSubagentCancel(p, r)
	case "tool.task_status":
		task, err := a.db.Task(p.ID)
		if err != nil || !inTask(task, thread) {
			return nil, domain.ErrNotFound
		}
		return task, nil
	case "tool.artifact_read":
		return a.toolReadArtifact(thread, p)
	case "tool.message_send", "tool.artifact_publish":
		return a.toolWrite(ctx, req.Method, p, r)
	case "tool.plugin_tools":
		th, err := a.db.Thread(thread)
		if err != nil {
			return []domain.PluginToolSpec{}, nil
		}
		projPath := th.Worktree
		if th.ProjectID != "" {
			if pr, perr := a.db.Project(th.ProjectID); perr == nil && strings.TrimSpace(pr.Path) != "" {
				projPath = pr.Path
			}
		}
		return a.visiblePluginTools(th.Worktree, projPath, th.Runtime), nil
	case "tool.plugin_call":
		th, err := a.db.Thread(thread)
		if err != nil {
			return nil, domain.ErrNotFound
		}
		projPath := th.Worktree
		if th.ProjectID != "" {
			if pr, perr := a.db.Project(th.ProjectID); perr == nil && strings.TrimSpace(pr.Path) != "" {
				projPath = pr.Path
			}
		}
		res, ierr := a.invokePlugin(ctx, InvokePluginParams{
			PluginID:    p.Target,
			Tool:        p.Name,
			Args:        p.ToolArgs,
			Worktree:    th.Worktree,
			ProjectPath: projPath,
			ThreadID:    th.ID,
			ThreadTitle: th.Title,
			Runtime:     th.Runtime,
		})
		if ierr != nil {
			return nil, ierr
		}
		if !res.OK && res.Error != "" {
			return nil, fmt.Errorf("plugin tool %s.%s: %s", p.Target, p.Name, res.Error)
		}
		if res.ValueJSON != "" {
			return json.RawMessage(res.ValueJSON), nil
		}
		return map[string]any{"ok": true, "text": res.Text}, nil
	case "tool.dag_node_context":
		if a.dag == nil {
			return DAGNodeToolContext{Bound: false}, nil
		}
		b := a.dag.bindingForAgentRun(r.ID)
		if b == nil {
			return DAGNodeToolContext{Bound: false}, nil
		}
		return DAGNodeToolContext{
			Bound:          true,
			DAGRunID:       b.dagRunID,
			NodeID:         b.nodeID,
			Attempt:        b.attempt,
			Outputs:        append([]string(nil), b.outputs...),
			AllowSubagents: b.allowSubagents,
			AllowAskUser:   b.allowAskUser,
		}, nil
	case "tool.dag_node_result":
		if a.dag == nil {
			return nil, fmt.Errorf("%w: run is not bound to an active DAG node attempt", domain.ErrInvalid)
		}
		b := a.dag.bindingForAgentRun(r.ID)
		if b == nil {
			return nil, fmt.Errorf("%w: run is not bound to an active DAG node attempt", domain.ErrInvalid)
		}
		var cleanPorts []string
		seen := make(map[string]bool, len(p.Ports))
		for _, port := range p.Ports {
			port = strings.TrimSpace(port)
			if port == "" || seen[port] {
				continue
			}
			seen[port] = true
			cleanPorts = append(cleanPorts, port)
		}
		if len(cleanPorts) == 0 {
			return nil, fmt.Errorf("%w: ports must be a non-empty array; valid outputs: %v", domain.ErrInvalid, b.outputs)
		}
		for _, port := range cleanPorts {
			valid := false
			for _, allowed := range b.outputs {
				if port == allowed {
					valid = true
					break
				}
			}
			if !valid {
				return nil, fmt.Errorf("%w: invalid output port %q; valid outputs are %v", domain.ErrInvalid, port, b.outputs)
			}
		}
		summary := truncateDAGSummary(p.Text, dagNodeSummaryMaxRunes)
		b.setReport(cleanPorts, summary, p.Artifacts)
		return DAGNodeResultReport{
			OK:        true,
			Ports:     cleanPorts,
			Summary:   summary,
			Artifacts: p.Artifacts,
		}, nil
	default:
		return nil, domain.ErrInvalid
	}
}

func inTask(t domain.Task, thread string) bool {
	return thread != "" && (t.SourceThreadID == thread || t.TargetThreadID == thread || t.WorkerThreadID == thread)
}

func (a *App) toolReadArtifact(thread string, p ToolParams) (any, error) {
	artifact, err := a.db.Artifact(p.ID)
	if p.Name != "" {
		if p.Target != thread {
			task, taskErr := a.db.Task(p.TaskID)
			if taskErr != nil || !inTask(task, thread) || !inTask(task, p.Target) {
				return nil, domain.ErrNotFound
			}
		}
		var record domain.PublishedArtifact
		record, err = a.db.Published(p.Target, p.Name, p.Revision)
		if err == nil {
			artifact, err = a.db.Artifact(record.ID)
		}
	}
	if err != nil {
		return nil, domain.ErrNotFound
	}
	run, err := a.db.Run(artifact.RunID)
	if err != nil {
		return nil, domain.ErrNotFound
	}
	if run.ThreadID != thread {
		task, err := a.db.Task(p.TaskID)
		if err != nil || !inTask(task, thread) ||
			(artifact.ID != task.SnapshotID && artifact.ID != task.EvidenceID && !(artifact.Kind == "published" && inTask(task, run.ThreadID))) {
			return nil, domain.ErrNotFound
		}
	}
	if artifact.Size > 112<<10 {
		return nil, fmt.Errorf("artifact exceeds the MCP response limit; inspect %s in kephal", artifact.ID)
	}
	data, err := workspace.LoadArtifact(a.dataDir, artifact)
	return json.RawMessage(data), err
}

func (a *App) toolWrite(ctx context.Context, method string, p ToolParams, r domain.Run) (any, error) {
	if method == "tool.message_send" && strings.TrimSpace(p.TaskID) == "" {
		return a.toolSendPeerMessage(ctx, p, r)
	}
	if p.Key == "" || len(p.Key) > 128 || strings.TrimSpace(p.Text) == "" || len(p.Text) > 20<<10 {
		return nil, domain.ErrInvalid
	}
	typed := p
	typed.Token = ""
	body, err := json.Marshal(typed)
	if err != nil {
		return nil, err
	}
	key := "mcp/" + domain.Digest([]byte(method+"\x00"+r.ThreadID+"\x00"+p.Target+"\x00"+p.Key))
	fingerprint := domain.Digest(body)
	if saved, err := a.db.Receipt(key, fingerprint); saved != nil || err != nil {
		return saved, err
	}
	switch method {
	case "tool.message_send":
		task, err := a.db.Task(p.TaskID)
		if err != nil || !inTask(task, p.Target) || !inTask(task, r.ThreadID) || p.Target == r.ThreadID {
			return nil, domain.ErrNotFound
		}
		return a.db.Command(ctx, key, fingerprint, func(c *store.Command) (any, error) {
			return c.SendNote(r, task, p.Target, p.Text)
		})
	case "tool.artifact_publish":
		if len(p.Name) == 0 || len(p.Name) > 120 {
			return nil, domain.ErrInvalid
		}
		artifact, err := a.makeArtifact(r.ID, "published", map[string]string{"name": p.Name, "text": p.Text})
		if err != nil {
			return nil, err
		}
		return a.db.Command(ctx, key, fingerprint, func(c *store.Command) (any, error) {
			return c.Publish(r, *artifact, p.Name)
		})
	}
	return nil, domain.ErrInvalid
}

func (a *App) toolSendPeerMessage(ctx context.Context, p ToolParams, r domain.Run) (any, error) {
	text := strings.TrimSpace(p.Text)
	targetID := strings.TrimSpace(p.Target)
	if targetID == "" || targetID == r.ThreadID || text == "" || len(text) > 20<<10 {
		return nil, domain.ErrInvalid
	}
	if a.collab == nil {
		return nil, domain.ErrInvalid
	}
	sender, err := a.db.Thread(r.ThreadID)
	if err != nil {
		return nil, domain.ErrNotFound
	}
	target, err := a.db.Thread(targetID)
	if err != nil {
		return nil, domain.ErrNotFound
	}
	if sender.ProjectID == "" || sender.ProjectID != target.ProjectID {
		return nil, domain.ErrNotFound
	}

	msg := a.collab.SendPeerMessage(PeerMessage{
		ProjectID:    sender.ProjectID,
		FromThreadID: sender.ID,
		FromTitle:    sender.Title,
		FromRuntime:  sender.Runtime,
		ToThreadID:   target.ID,
		Text:         text,
	})

	if p.Wake && a.collab.AllowPeerWake(r.ID, target.ID) {
		senderLabel := strings.TrimSpace(sender.Title)
		if senderLabel == "" {
			senderLabel = sender.ID
		}
		note := domain.FormatPeerMessage(senderLabel, sender.Runtime, sender.ID, text)
		if activeRun, err := a.db.ActiveRun(target.ID); err == nil && activeRun.State == domain.Running && activeRun.ProviderID != "" && activeRun.Kind == "agent" && target.TaskID == "" && domain.RuntimeSupportsSteer(target.Runtime) {
			unlock, err := a.lockEntity(ctx, "run:"+activeRun.ID)
			if err != nil {
				return msg, nil
			}
			defer unlock()
			controls := a.activeControls(activeRun.ID)
			if controls != nil && len(controls) < cap(controls)-1 {
				entryID := "peer-" + msg.ID
				cmdKey := "peer-steer/" + msg.ID
				fp := domain.Digest([]byte(activeRun.ID + "\x00" + entryID + "\x00" + note))
				if _, err := a.db.Command(ctx, cmdKey, fp, func(c *store.Command) (any, error) {
					return c.SteerPeer(activeRun.ID, entryID, senderLabel, note)
				}); err == nil {
					select {
					case controls <- agent.Control{Kind: "steer", ID: entryID, Text: note}:
						msg.WokeTarget = true
					default:
						_ = a.db.Updates(ctx, activeRun, "peer", []store.Update{{
							ID:     entryID,
							Kind:   "steer",
							Status: "not_delivered",
						}})
					}
				}
			}
		}
		if !msg.WokeTarget && !a.isThreadActiveContext(ctx, target.ID) {
			cmdKey := "peer-wake/" + msg.ID
			fp := domain.Digest([]byte(target.ID + "\x00" + note))
			if _, err := a.db.Command(ctx, cmdKey, fp, func(c *store.Command) (any, error) {
				return c.Enqueue(target.ID, note, "agent", false)
			}); err == nil {
				msg.WokeTarget = true
			}
		}
	}
	return msg, nil
}
