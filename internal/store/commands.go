package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func (c *Command) Import(project domain.Project, pathKey string) (domain.Project, error) {
	old, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE path=?", pathKey)
	if err == nil {
		project.ID = old.ID
		if strings.TrimSpace(old.Name) != "" {
			project.Name = old.Name
		}
		project.Icon = old.Icon
		project.Pinned = old.Pinned
		project.Archived = old.Archived
		project.DefaultRuntime = old.DefaultRuntime
		project.DefaultModel = old.DefaultModel
		project.DefaultEffort = old.DefaultEffort
		project.DefaultServiceTier = old.DefaultServiceTier
		project.WorkspaceMode = old.WorkspaceMode
	} else if !errors.Is(err, domain.ErrNotFound) {
		return project, err
	}
	_, err = event(c.tx, "ProjectImported", "host", "", "", 0)
	if err != nil {
		return project, err
	}
	return project, put(c.tx, project, `INSERT INTO projects(id,path,data) VALUES(?,?,?)
		ON CONFLICT(path) DO UPDATE SET data=excluded.data`, project.ID, pathKey)
}

// ProjectPatch specifies partial updates to a persisted project's metadata and defaults.
type ProjectPatch struct {
	Name               *string
	Icon               *domain.ProjectIcon
	ResetIcon          bool
	Pinned             *bool
	Archived           *bool
	DefaultRuntime     *string
	DefaultModel       *string
	DefaultEffort      *domain.EffortLevel
	DefaultServiceTier *domain.ServiceTier
	ResetModelDefaults bool
	WorkspaceMode      *domain.WorkspaceMode
}

// UpdateProject applies partial settings updates to an existing project record.
func (c *Command) UpdateProject(id string, patch ProjectPatch) (domain.Project, error) {
	proj, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE id=?", id)
	if err != nil {
		return proj, err
	}
	if patch.Name != nil {
		name := strings.TrimSpace(*patch.Name)
		if name == "" {
			return proj, fmt.Errorf("%w: project name cannot be empty", domain.ErrInvalid)
		}
		proj.Name = name
	}
	if patch.ResetIcon {
		proj.Icon = nil
	} else if patch.Icon != nil {
		if patch.Icon.IsZero() {
			proj.Icon = nil
		} else {
			ic := *patch.Icon
			proj.Icon = &ic
		}
	}
	if patch.Pinned != nil {
		proj.Pinned = *patch.Pinned
	}
	if patch.Archived != nil {
		proj.Archived = *patch.Archived
	}
	if patch.ResetModelDefaults {
		proj.DefaultRuntime = ""
		proj.DefaultModel = ""
		proj.DefaultEffort = domain.EffortDefault
		proj.DefaultServiceTier = domain.TierDefault
	} else {
		if patch.DefaultRuntime != nil {
			proj.DefaultRuntime = strings.ToLower(strings.TrimSpace(*patch.DefaultRuntime))
		}
		if patch.DefaultModel != nil {
			proj.DefaultModel = strings.TrimSpace(*patch.DefaultModel)
		}
		if patch.DefaultEffort != nil {
			proj.DefaultEffort = domain.NormalizeEffortLevel(*patch.DefaultEffort)
		}
		if patch.DefaultServiceTier != nil {
			proj.DefaultServiceTier = domain.NormalizeServiceTier(*patch.DefaultServiceTier)
		}
	}
	if patch.WorkspaceMode != nil {
		proj.WorkspaceMode = domain.NormalizeWorkspaceMode(*patch.WorkspaceMode)
	}
	if _, err := event(c.tx, "ProjectUpdated", "host", "", "", 0); err != nil {
		return proj, err
	}
	b, err := json.Marshal(proj)
	if err != nil {
		return proj, err
	}
	_, err = c.tx.Exec("UPDATE projects SET data=? WHERE id=?", b, id)
	return proj, err
}

// SyncWorkspaceBranch updates persisted Git branch & base commit metadata on the
// matching project and every session thread sharing the same working directory so
// topbar, sidebar, and diff baselines stay instantaneously synchronized after checkout.
func (c *Command) SyncWorkspaceBranch(projectID, threadID, branch, baseCommit string, matchesDir func(string) bool) error {
	branch = strings.TrimSpace(branch)
	baseCommit = strings.TrimSpace(baseCommit)
	if branch == "" {
		return nil
	}
	if projectID != "" {
		proj, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE id=?", projectID)
		if err == nil {
			if matchesDir == nil || matchesDir(proj.Path) || (proj.GitRoot != "" && matchesDir(proj.GitRoot)) {
				if proj.Branch != branch || (baseCommit != "" && proj.BaseCommit != baseCommit) {
					proj.Branch = branch
					if baseCommit != "" {
						proj.BaseCommit = baseCommit
					}
					if _, err := event(c.tx, "ProjectUpdated", "host", "", "", 0); err != nil {
						return err
					}
					b, err := json.Marshal(proj)
					if err != nil {
						return err
					}
					if _, err := c.tx.Exec("UPDATE projects SET data=? WHERE id=?", b, proj.ID); err != nil {
						return err
					}
				}
			}
		} else if !errors.Is(err, domain.ErrNotFound) {
			return err
		}
	}

	var rows *sql.Rows
	var err error
	if projectID != "" {
		rows, err = c.tx.Query("SELECT data FROM threads WHERE project_id=?", projectID)
	} else if threadID != "" {
		rows, err = c.tx.Query("SELECT data FROM threads WHERE id=?", threadID)
	} else {
		return nil
	}
	if err != nil {
		return err
	}
	var toUpdate []domain.Thread
	for rows.Next() {
		var raw []byte
		if err := rows.Scan(&raw); err != nil {
			rows.Close()
			return err
		}
		var t domain.Thread
		if err := json.Unmarshal(raw, &t); err != nil {
			continue
		}
		if (threadID != "" && t.ID == threadID) || (matchesDir != nil && t.Worktree != "" && matchesDir(t.Worktree)) {
			if t.Branch != branch || (baseCommit != "" && t.BaseCommit != baseCommit) {
				t.Branch = branch
				if baseCommit != "" {
					t.BaseCommit = baseCommit
				}
				toUpdate = append(toUpdate, t)
			}
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}
	for _, t := range toUpdate {
		if _, err := event(c.tx, "ThreadConfigChanged", "host", t.ID, "", t.Epoch); err != nil {
			return err
		}
		if err := saveThread(c.tx, t); err != nil {
			return err
		}
	}
	return nil
}

// RemoveProject removes a project and its in-app session metadata from SQLite
// without touching any directory or files on disk. Returns the removed thread IDs.
func (c *Command) RemoveProject(id string) ([]string, error) {
	if _, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE id=?", id); err != nil {
		return nil, err
	}
	var active int
	if err := c.tx.QueryRow(`SELECT COUNT(*) FROM runs r
		JOIN threads t ON t.id = r.thread_id
		WHERE t.project_id=? AND r.state IN ('dispatching','running','cancelling','needs_reconcile')`, id).Scan(&active); err != nil {
		return nil, err
	}
	if active > 0 {
		return nil, fmt.Errorf("%w: stop active runs in this project before removing it", domain.ErrConflict)
	}

	rows, err := c.tx.Query("SELECT id FROM threads WHERE project_id=?", id)
	if err != nil {
		return nil, err
	}
	var threadIDs []string
	for rows.Next() {
		var tid string
		if err := rows.Scan(&tid); err != nil {
			_ = rows.Close()
			return nil, err
		}
		threadIDs = append(threadIDs, tid)
	}
	if err := rows.Close(); err != nil {
		return nil, err
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}

	stmts := []struct {
		sql  string
		args []any
	}{
		{
			`DELETE FROM mailbox_notes
			 WHERE sender_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR task_id IN (
			        SELECT id FROM tasks
			        WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    )`,
			[]any{id, id, id, id, id},
		},
		{
			`DELETE FROM messages
			 WHERE sender_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR task_id IN (
			        SELECT id FROM tasks
			        WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    )`,
			[]any{id, id, id, id, id},
		},
		{
			`DELETE FROM reviews
			 WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))
			    OR task_id IN (
			        SELECT id FROM tasks
			        WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    )`,
			[]any{id, id, id, id},
		},
		{
			`DELETE FROM tasks
			 WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id, id, id},
		},
		{
			`DELETE FROM published_artifacts
			 WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR artifact_id IN (SELECT id FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)))`,
			[]any{id, id},
		},
		{
			`DELETE FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM approvals WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM outbox WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM leases WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM timeline WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id},
		},
		{
			`DELETE FROM timeline_chunks WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id},
		},
		{
			`DELETE FROM run_usage WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?) OR run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id, id},
		},
		{
			`DELETE FROM thread_blobs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id},
		},
		{
			`DELETE FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id},
		},
		{
			`DELETE FROM threads WHERE project_id=?`,
			[]any{id},
		},
		{
			`DELETE FROM projects WHERE id=?`,
			[]any{id},
		},
	}
	for _, st := range stmts {
		if _, err := c.tx.Exec(st.sql, st.args...); err != nil {
			return nil, err
		}
	}
	if _, err := event(c.tx, "ProjectRemoved", "host", "", "", 0); err != nil {
		return nil, err
	}
	return threadIDs, nil
}

func (c *Command) CreateThread(thread domain.Thread) (domain.Thread, error) {
	if k := domain.ModelEffortKey(thread.Runtime, thread.Model); k != "" && thread.Effort != domain.EffortDefault {
		if thread.ModelEfforts == nil {
			thread.ModelEfforts = make(map[string]domain.EffortLevel)
		}
		if _, exists := thread.ModelEfforts[k]; !exists {
			thread.ModelEfforts[k] = domain.NormalizeEffortLevel(thread.Effort)
		}
	}
	now := time.Now().UTC()
	if thread.StorageTier == "" {
		thread.StorageTier = domain.StorageTierWarm
	}
	if thread.LastActiveAt.IsZero() {
		thread.LastActiveAt = now
	}
	seq, err := event(c.tx, "ThreadCreated", "host", thread.ID, "", 0)
	if err != nil {
		return thread, err
	}
	return thread, put(c.tx, thread, `INSERT INTO threads(id,project_id,worktree,ordinal,storage_tier,last_active_at,data) VALUES(?,?,?,?,?,?,?)`,
		thread.ID, thread.ProjectID, thread.Worktree, seq, thread.StorageTier, thread.LastActiveAt.Format(time.RFC3339Nano))
}

func cloneAgentMentions(delegations []domain.AgentMention) []domain.AgentMention {
	if len(delegations) == 0 {
		return nil
	}
	out := make([]domain.AgentMention, len(delegations))
	for i, d := range delegations {
		if d.ReadOnly != nil {
			ro := *d.ReadOnly
			d.ReadOnly = &ro
		}
		out[i] = d
	}
	return out
}

func agentMentionsEqual(a, b []domain.AgentMention) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].ID != b[i].ID || a[i].Raw != b[i].Raw || a[i].Agent != b[i].Agent ||
			a[i].Model != b[i].Model || a[i].Effort != b[i].Effort ||
			a[i].Start != b[i].Start || a[i].End != b[i].End {
			return false
		}
		if (a[i].ReadOnly == nil) != (b[i].ReadOnly == nil) {
			return false
		}
		if a[i].ReadOnly != nil && *a[i].ReadOnly != *b[i].ReadOnly {
			return false
		}
	}
	return true
}

func (c *Command) Draft(id, text string) (bool, error) {
	return c.DraftWithDelegations(id, text, nil)
}

func (c *Command) DraftWithDelegations(id, text string, delegations []domain.AgentMention) (bool, error) {
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", id)
	if err != nil {
		return true, err
	}
	cleanDels := cloneAgentMentions(delegations)
	if t.Draft == text && agentMentionsEqual(t.DraftDelegations, cleanDels) {
		return true, nil
	}
	t.Draft = text
	t.DraftDelegations = cleanDels
	if _, err := event(c.tx, "DraftSaved", "host", t.ID, "", t.Epoch); err != nil {
		return false, err
	}
	return true, saveThread(c.tx, t)
}

type ThreadConfigUpdate struct {
	Runtime        *string
	Model          *string
	Effort         *domain.EffortLevel
	PermissionMode *domain.PermissionMode
	ServiceTier    *domain.ServiceTier
	Orchestrator   *domain.OrchestratorConfig
	ContextWindow  *domain.ContextWindowSelection
	DefaultModel   string // Effective Codex default when the session has no explicit model.
}

func (c *Command) SetThreadMode(id string, mode domain.PermissionMode) (domain.Thread, error) {
	return c.UpdateThreadConfig(id, ThreadConfigUpdate{PermissionMode: &mode})
}

// SetThreadTitle updates a session's title and emits a ThreadConfigChanged event.
// When expectedTitle is non-empty and the stored title has already changed (e.g. due
// to a manual user rename), the update is skipped cleanly to avoid overwriting newer edits.
func (c *Command) SetThreadTitle(id, title, expectedTitle string) (domain.Thread, error) {
	title = strings.TrimSpace(title)
	if title == "" || len(title) > 240 {
		return domain.Thread{}, domain.ErrInvalid
	}
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", id)
	if err != nil {
		return domain.Thread{}, err
	}
	if expectedTitle != "" && t.Title != expectedTitle {
		return t, nil
	}
	if t.Title == title {
		return t, nil
	}
	t.Title = title
	if _, err := event(c.tx, "ThreadConfigChanged", "host", t.ID, "", t.Epoch); err != nil {
		return domain.Thread{}, err
	}
	return t, saveThread(c.tx, t)
}

func (c *Command) UpdateThreadConfig(id string, update ThreadConfigUpdate) (domain.Thread, error) {
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", id)
	if err != nil {
		return domain.Thread{}, err
	}
	if t.Role == "reviewer" || t.TaskID != "" {
		return domain.Thread{}, fmt.Errorf("%w: session settings cannot be changed for task or reviewer sessions", domain.ErrConflict)
	}
	var active int
	if err := c.tx.QueryRow(`SELECT COUNT(*) FROM runs WHERE thread_id=? AND state IN ('dispatching','running','cancelling','needs_reconcile')`, id).Scan(&active); err != nil {
		return domain.Thread{}, err
	}
	if active > 0 {
		return domain.Thread{}, fmt.Errorf("%w: wait for the active run to finish before changing session settings", domain.ErrConflict)
	}

	previousRT, previousModel, previousWindow := t.Runtime, t.Model, t.ContextWindow
	if prevKey := domain.ModelEffortKey(previousRT, previousModel); prevKey != "" && t.Effort != domain.EffortDefault {
		if t.ModelEfforts == nil {
			t.ModelEfforts = make(map[string]domain.EffortLevel)
		}
		if _, exists := t.ModelEfforts[prevKey]; !exists {
			t.ModelEfforts[prevKey] = domain.NormalizeEffortLevel(t.Effort)
		}
	}
	switchedRuntime := false
	var (
		handoffEntryID string
		handoffOrigin  string
		handoffUnsync  int
	)
	if update.Runtime != nil {
		nextRT := strings.ToLower(strings.TrimSpace(*update.Runtime))
		if nextRT != "" && nextRT != t.Runtime {
			prevRT := t.Runtime
			switchedRuntime = true
			if t.RuntimeSessions == nil {
				t.RuntimeSessions = make(map[string]string)
			}
			if t.RuntimeSessionSeqs == nil {
				t.RuntimeSessionSeqs = make(map[string]int64)
			}
			targetSeq := t.RuntimeSessionSeqs[nextRT]
			maxConvSeq, unsyncedCount, err := threadConvStatsTx(c.tx, t.ID, targetSeq)
			if err != nil {
				return domain.Thread{}, err
			}
			handoffUnsync = unsyncedCount
			if t.ProviderID != "" {
				t.RuntimeSessions[prevRT] = t.ProviderID
				if t.RuntimeSessionSeqs[prevRT] == 0 && maxConvSeq > 0 {
					// Legacy single-runtime thread: outgoing native session owns all prior turns.
					t.RuntimeSessionSeqs[prevRT] = maxConvSeq
				}
			}
			t.Runtime = nextRT
			t.ProviderID = t.RuntimeSessions[nextRT]
			if update.Model == nil {
				t.Model = ""
			}
			if !domain.RuntimeSupportsSpeed(nextRT) && update.ServiceTier == nil {
				t.ServiceTier = ""
			}
			if update.Effort == nil {
				nextModel := ""
				if update.Model != nil {
					nextModel = strings.TrimSpace(*update.Model)
				}
				if nextModel == "" {
					nextModel = strings.TrimSpace(update.DefaultModel)
				}
				restored := false
				if k := domain.ModelEffortKey(nextRT, nextModel); k != "" && t.ModelEfforts != nil {
					if mem, ok := t.ModelEfforts[k]; ok {
						t.Effort = domain.NormalizeEffortLevel(mem)
						restored = true
					}
				}
				if !restored && t.Effort != domain.EffortDefault {
					supported := false
					norm := domain.NormalizeEffortLevel(t.Effort)
					for _, lvl := range domain.SupportedEfforts(nextRT) {
						if lvl == norm {
							supported = true
							break
						}
					}
					if !supported {
						t.Effort = domain.EffortDefault
					}
				}
			}
			handoffEntryID = fmt.Sprintf("%s/handoff/%d", t.ID, maxConvSeq)
			if handoffUnsync > 0 {
				handoffOrigin = prevRT
				if t.PendingHandoffFrom != "" {
					handoffOrigin = t.PendingHandoffFrom
				}
				t.PendingHandoffFrom = handoffOrigin
			} else {
				t.PendingHandoffFrom = ""
			}
		}
	}

	if update.Model != nil {
		nextModel := strings.TrimSpace(*update.Model)
		if !switchedRuntime && update.Effort == nil && !strings.EqualFold(nextModel, previousModel) {
			if k := domain.ModelEffortKey(t.Runtime, nextModel); k != "" && t.ModelEfforts != nil {
				if mem, ok := t.ModelEfforts[k]; ok {
					t.Effort = domain.NormalizeEffortLevel(mem)
				}
			}
		}
		t.Model = nextModel
	}
	if update.Effort != nil {
		t.Effort = domain.NormalizeEffortLevel(*update.Effort)
	}
	if update.PermissionMode != nil {
		t.PermissionMode = domain.NormalizePermissionMode(*update.PermissionMode)
	}
	if update.ServiceTier != nil {
		t.ServiceTier = domain.NormalizeServiceTier(*update.ServiceTier)
	}
	if update.Orchestrator != nil {
		t.Orchestrator = domain.NormalizeOrchestratorConfig(update.Orchestrator)
	}
	modelChanged := switchedRuntime || !strings.EqualFold(t.Model, previousModel)
	if modelChanged {
		t.ContextWindow = 0
	}
	if choice := update.ContextWindow; choice != nil {
		model := t.Model
		if model == "" {
			model = update.DefaultModel
		}
		if t.Runtime != "codex" || model == "" || !strings.EqualFold(model, choice.Model) {
			return domain.Thread{}, fmt.Errorf("%w: the session model changed before the context window was saved", domain.ErrConflict)
		}
		if t.Model == "" && choice.Tokens > 0 {
			t.Model = model
		}
		t.ContextWindow = choice.Tokens
	}
	if update.Effort != nil || update.Model != nil || switchedRuntime {
		effModel := strings.TrimSpace(t.Model)
		if effModel == "" {
			effModel = strings.TrimSpace(update.DefaultModel)
		}
		if k := domain.ModelEffortKey(t.Runtime, effModel); k != "" {
			if t.ModelEfforts == nil {
				t.ModelEfforts = make(map[string]domain.EffortLevel)
			}
			t.ModelEfforts[k] = domain.NormalizeEffortLevel(t.Effort)
		}
	}
	seq, err := event(c.tx, "ThreadConfigChanged", "host", t.ID, "", t.Epoch)
	if err != nil {
		return domain.Thread{}, err
	}
	if modelChanged || t.ContextWindow != previousWindow {
		t.ContextWindowSeq = seq
	}
	if switchedRuntime && handoffEntryID != "" {
		if handoffUnsync > 0 {
			if err := saveEntry(c.tx, t.ID, domain.Entry{
				Seq:    seq,
				ID:     handoffEntryID,
				Kind:   "handoff",
				Title:  handoffOrigin + "->" + t.Runtime,
				Text:   t.Model,
				Status: "pending",
			}); err != nil {
				return domain.Thread{}, err
			}
		} else {
			if _, err := c.tx.Exec(`DELETE FROM timeline WHERE thread_id=? AND id=? AND json_extract(CAST(data AS TEXT),'$.Status')='pending'`,
				t.ID, handoffEntryID); err != nil {
				return domain.Thread{}, err
			}
		}
	}
	return t, saveThread(c.tx, t)
}

func saveThread(tx *sql.Tx, t domain.Thread) error {
	tier := t.StorageTier
	if tier == "" {
		if t.Archived {
			tier = domain.StorageTierArchived
		} else {
			tier = domain.StorageTierWarm
		}
		t.StorageTier = tier
	}
	b, err := json.Marshal(t)
	if err != nil {
		return err
	}
	lastActive := ""
	if !t.LastActiveAt.IsZero() {
		lastActive = t.LastActiveAt.UTC().Format(time.RFC3339Nano)
	}
	archivedAt := ""
	if !t.ArchivedAt.IsZero() {
		archivedAt = t.ArchivedAt.UTC().Format(time.RFC3339Nano)
	}
	_, err = tx.Exec(`UPDATE threads
		SET data=?, storage_tier=?,
		    last_active_at=CASE WHEN ?<>'' THEN ? ELSE last_active_at END,
		    archived_at=?, archive_mode=?, archive_bytes=?
		WHERE id=?`,
		b, tier, lastActive, lastActive, archivedAt, t.ArchiveMode, t.ArchiveBytes, t.ID)
	return err
}

func saveRun(tx *sql.Tx, r domain.Run) error {
	b, err := json.Marshal(r)
	if err != nil {
		return err
	}
	_, err = tx.Exec("UPDATE runs SET state=?,data=? WHERE id=?", r.State, b, r.ID)
	return err
}

func saveEntry(tx *sql.Tx, thread string, e domain.Entry) error {
	e = stripEntryForStorage(e, false)
	return put(tx, e, `INSERT INTO timeline(id,thread_id,seq,run_id,data) VALUES(?,?,?,?,?)
		ON CONFLICT(id) DO UPDATE SET run_id=excluded.run_id,data=excluded.data`, e.ID, thread, e.Seq, e.RunID)
}

func (c *Command) Enqueue(threadID, input, kind string, clearDraft bool) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, "", nil, nil, nil)
}

func (c *Command) EnqueueWithAttachments(threadID, input, kind string, clearDraft bool, attachments []domain.Attachment) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, "", attachments, nil, nil)
}

func (c *Command) EnqueueWithAttachmentsAndSkills(threadID, input, kind string, clearDraft bool, attachments []domain.Attachment, skills []domain.SkillInvocation) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, "", attachments, skills, nil)
}

func (c *Command) EnqueueWithMedia(threadID, input, kind string, clearDraft bool, attachments []domain.Attachment, skills []domain.SkillInvocation, delegations []domain.AgentMention) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, "", attachments, skills, delegations)
}

func (c *Command) enqueue(threadID, input, kind string, clearDraft bool, taskID string) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, taskID, nil, nil, nil)
}

func (c *Command) enqueueWithMedia(threadID, input, kind string, clearDraft bool, taskID string, attachments []domain.Attachment, skills []domain.SkillInvocation, delegations []domain.AgentMention) (domain.Run, error) {
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", threadID)
	if err != nil {
		return domain.Run{}, err
	}
	if t.TaskID != "" && t.TaskID != taskID {
		return domain.Run{}, fmt.Errorf("%w: task worktree is reserved for its worker and verification", domain.ErrConflict)
	}
	var queued int
	if err := c.tx.QueryRow("SELECT COUNT(*) FROM runs WHERE thread_id=? AND state='queued'", threadID).Scan(&queued); err != nil {
		return domain.Run{}, err
	}
	if queued >= 32 {
		return domain.Run{}, fmt.Errorf("%w: the session queue is full", domain.ErrConflict)
	}
	var atts []domain.Attachment
	if len(attachments) > 0 {
		atts = append([]domain.Attachment(nil), attachments...)
	}
	var sks []domain.SkillInvocation
	if len(skills) > 0 {
		sks = append([]domain.SkillInvocation(nil), skills...)
	}
	var dels []domain.AgentMention
	if len(delegations) > 0 {
		dels = cloneAgentMentions(delegations)
	}
	r := domain.Run{
		ID: domain.ID(), ThreadID: threadID, Input: input, Kind: kind,
		State: domain.Queued, CreatedAt: time.Now().UTC(), TaskID: taskID,
		Attachments: atts, Skills: sks, Delegations: dels,
	}
	seq, err := event(c.tx, "RunQueued", "host", threadID, r.ID, t.Epoch)
	if err != nil {
		return r, err
	}
	if err := put(c.tx, r, "INSERT INTO runs(id,thread_id,state,ordinal,data) VALUES(?,?,?,?,?)", r.ID, threadID, r.State, seq); err != nil {
		return r, err
	}
	if _, err := txExecOutbox(c.tx, r.ID, seq); err != nil {
		return r, err
	}
	if clearDraft && ((t.Draft == input || strings.TrimSpace(t.Draft) == strings.TrimSpace(input)) || len(t.DraftDelegations) > 0) {
		t.Draft = ""
		t.DraftDelegations = nil
		if err := saveThread(c.tx, t); err != nil {
			return r, err
		}
	}
	if kind == "agent" {
		// Defer writing the user's input bubble until Claim() dispatches the run,
		// so queued messages stay cleanly in the queue stack and never interleave
		// mid-stream with an active assistant response.
		return r, nil
	}
	return r, saveEntry(c.tx, threadID, domain.Entry{
		Seq: seq, ID: r.ID + "/input", RunID: r.ID, Kind: "input",
		Title: inputTitle(kind), Text: input, Attachments: atts, Skills: sks, Delegations: dels,
	})
}

func txExecOutbox(tx *sql.Tx, runID string, seq int64) (sql.Result, error) {
	return tx.Exec("INSERT INTO outbox(run_id,state,ordinal) VALUES(?,'queued',?)", runID, seq)
}

func inputTitle(kind string) string {
	switch kind {
	case "check":
		return "Verification command"
	case "review":
		return "Review evidence"
	case "browser":
		return "Browser check"
	default:
		return "User"
	}
}

func (c *Command) FileSaved(thread string) (bool, error) {
	_, err := event(c.tx, "FileSaved", "host", thread, "", 0)
	if err != nil {
		return false, err
	}
	err = c.staleTaskForThread(thread)
	return err == nil, err
}

// DeleteThreadResult holds metadata needed for post-commit disk cleanup after deleting a thread.
type DeleteThreadResult struct {
	ThreadID       string
	NativeSessions map[string]string
}

// DeleteThread removes a single session thread and all its SQLite records (runs, timeline,
// chunks, usage, tasks, approvals, artifacts) without touching workspace source files.
func (c *Command) DeleteThread(id string) (DeleteThreadResult, error) {
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", id)
	if err != nil {
		return DeleteThreadResult{}, err
	}
	var active int
	if err := c.tx.QueryRow(`SELECT COUNT(*) FROM runs WHERE thread_id=? AND state IN ('dispatching','running','cancelling','needs_reconcile')`, id).Scan(&active); err != nil {
		return DeleteThreadResult{}, err
	}
	if active > 0 {
		return DeleteThreadResult{}, fmt.Errorf("%w: stop active runs before deleting this session", domain.ErrConflict)
	}

	nativeSessions := make(map[string]string)
	for rt, sid := range t.RuntimeSessions {
		if strings.TrimSpace(rt) != "" && strings.TrimSpace(sid) != "" {
			nativeSessions[strings.ToLower(strings.TrimSpace(rt))] = strings.TrimSpace(sid)
		}
	}
	if strings.TrimSpace(t.Runtime) != "" && strings.TrimSpace(t.ProviderID) != "" {
		nativeSessions[strings.ToLower(strings.TrimSpace(t.Runtime))] = strings.TrimSpace(t.ProviderID)
	}

	stmts := []struct {
		sql  string
		args []any
	}{
		{
			`DELETE FROM mailbox_notes
			 WHERE sender_thread_id=? OR target_thread_id=?
			    OR task_id IN (SELECT id FROM tasks WHERE source_thread_id=? OR target_thread_id=? OR worker_thread_id=?)`,
			[]any{id, id, id, id, id},
		},
		{
			`DELETE FROM messages
			 WHERE sender_thread_id=? OR target_thread_id=?
			    OR task_id IN (SELECT id FROM tasks WHERE source_thread_id=? OR target_thread_id=? OR worker_thread_id=?)`,
			[]any{id, id, id, id, id},
		},
		{
			`DELETE FROM reviews
			 WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)
			    OR task_id IN (SELECT id FROM tasks WHERE source_thread_id=? OR target_thread_id=? OR worker_thread_id=?)`,
			[]any{id, id, id, id},
		},
		{
			`DELETE FROM tasks WHERE source_thread_id=? OR target_thread_id=? OR worker_thread_id=?`,
			[]any{id, id, id},
		},
		{
			`DELETE FROM published_artifacts
			 WHERE thread_id=?
			    OR artifact_id IN (SELECT id FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?))`,
			[]any{id, id},
		},
		{`DELETE FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)`, []any{id}},
		{`DELETE FROM approvals WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)`, []any{id}},
		{`DELETE FROM outbox WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)`, []any{id}},
		{`DELETE FROM leases WHERE thread_id=? OR run_id IN (SELECT id FROM runs WHERE thread_id=?)`, []any{id, id}},
		{`DELETE FROM timeline WHERE thread_id=?`, []any{id}},
		{`DELETE FROM timeline_chunks WHERE thread_id=?`, []any{id}},
		{`DELETE FROM run_usage WHERE thread_id=? OR run_id IN (SELECT id FROM runs WHERE thread_id=?)`, []any{id, id}},
		{`DELETE FROM thread_blobs WHERE thread_id=?`, []any{id}},
		{`DELETE FROM runs WHERE thread_id=?`, []any{id}},
		{`DELETE FROM threads WHERE id=?`, []any{id}},
	}
	for _, st := range stmts {
		if _, err := c.tx.Exec(st.sql, st.args...); err != nil {
			return DeleteThreadResult{}, err
		}
	}
	if _, err := event(c.tx, "ThreadDeleted", "host", id, "", t.Epoch); err != nil {
		return DeleteThreadResult{}, err
	}
	return DeleteThreadResult{ThreadID: id, NativeSessions: nativeSessions}, nil
}

// MarkNativeSessionEvicted clears a thread's native provider session handle after its
// on-disk native cache was reclaimed by LRU eviction, storing a handoff summary so the
// next turn transparently resumes via Canonical Store handoff.
func (s *Store) MarkNativeSessionEvicted(ctx context.Context, threadID, runtimeID, summary string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		t, err := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", threadID)
		if err != nil {
			return err
		}
		var active int
		if err := tx.QueryRow(`SELECT COUNT(*) FROM runs WHERE thread_id=? AND state IN ('dispatching','running','cancelling','needs_reconcile')`, threadID).Scan(&active); err != nil {
			return err
		}
		if active > 0 {
			return domain.ErrConflict
		}
		rt := strings.ToLower(strings.TrimSpace(runtimeID))
		if rt == "" || strings.EqualFold(t.Runtime, rt) {
			t.ProviderID = ""
		}
		if t.RuntimeSessions != nil {
			if rt == "" {
				t.RuntimeSessions = nil
			} else {
				delete(t.RuntimeSessions, rt)
			}
		}
		if t.RuntimeSessionSeqs != nil {
			if rt == "" {
				t.RuntimeSessionSeqs = nil
			} else {
				delete(t.RuntimeSessionSeqs, rt)
			}
		}
		t.NativeEvicted = true
		if strings.TrimSpace(summary) != "" {
			t.HandoffSummary = strings.TrimSpace(summary)
		}
		return saveThread(tx, t)
	})
}

// ListThreadsWithNativeSessions returns non-archived warm threads that hold a bound
// native provider session for runtimeID, ordered oldest-active first (LRU eviction order).
func (s *Store) ListThreadsWithNativeSessions(runtimeID string) ([]domain.Thread, error) {
	rt := strings.ToLower(strings.TrimSpace(runtimeID))
	rows, err := s.rdb.Query(`SELECT data FROM threads
		WHERE storage_tier = 'warm'
		  AND NOT EXISTS(SELECT 1 FROM runs r WHERE r.thread_id = threads.id AND r.state IN ('dispatching','running','cancelling','needs_reconcile'))
		ORDER BY last_active_at ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []domain.Thread
	for rows.Next() {
		var raw []byte
		if err := rows.Scan(&raw); err != nil {
			return nil, err
		}
		var t domain.Thread
		if json.Unmarshal(raw, &t) != nil {
			continue
		}
		if rt == "" {
			if t.ProviderID != "" || len(t.RuntimeSessions) > 0 {
				out = append(out, t)
			}
			continue
		}
		if (strings.EqualFold(t.Runtime, rt) && t.ProviderID != "") || (t.RuntimeSessions != nil && t.RuntimeSessions[rt] != "") {
			out = append(out, t)
		}
	}
	return out, rows.Err()
}
