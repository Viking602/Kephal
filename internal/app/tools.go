package app

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"sync"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
	"vortex/internal/workspace"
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
	if err != nil || r.Epoch != bound.Epoch || r.State != domain.Running || r.InstanceID != bound.InstanceID {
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
}

type ToolThread struct {
	ID, Title, Runtime, ProjectID string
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
		out := []ToolThread{}
		allowed := map[string]bool{thread: true}
		for _, task := range snap.Tasks {
			for _, participant := range []string{task.SourceThreadID, task.TargetThreadID, task.WorkerThreadID} {
				allowed[participant] = true
			}
		}
		for _, t := range snap.Threads {
			if allowed[t.ID] {
				out = append(out, ToolThread{ID: t.ID, Title: t.Title, Runtime: t.Runtime, ProjectID: t.ProjectID})
			}
		}
		return out, nil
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
		return nil, fmt.Errorf("artifact exceeds the MCP response limit; inspect %s in vortex", artifact.ID)
	}
	data, err := workspace.LoadArtifact(a.dataDir, artifact)
	return json.RawMessage(data), err
}

func (a *App) toolWrite(ctx context.Context, method string, p ToolParams, r domain.Run) (any, error) {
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
