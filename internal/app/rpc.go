package app

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

// ProbeParams optionally scopes a probe RPC call to a single runtime,
// forces bypassing the cache, opts in to explicit user-initiated CLI quota
// checks (`ManualQuota`), triggers a deduplicated cold-start quota sync
// (`ColdStart`), or returns immediately with cached entries only.
type ProbeParams struct {
	Runtime     string `json:"Runtime,omitempty"`
	Force       bool   `json:"Force,omitempty"`
	ManualQuota bool   `json:"ManualQuota,omitempty"`
	ColdStart   bool   `json:"ColdStart,omitempty"`
	CachedOnly  bool   `json:"CachedOnly,omitempty"`
}

type ThreadParams struct {
	ThreadID            string
	ExtraThreads        []string         `json:"ExtraThreads,omitempty"`
	Limit               int              `json:"Limit,omitempty"`
	MaxTurns            int              `json:"MaxTurns,omitempty"`
	AfterSeq            int64            `json:"AfterSeq,omitempty"`
	Compact             bool             `json:"Compact,omitempty"`
	SkipExtras          bool             `json:"SkipExtras,omitempty"`
	TimelineEventsAfter int64            `json:"TimelineEventsAfter,omitempty"`
	TimelineCursors     map[string]int64 `json:"TimelineCursors,omitempty"`
}
type ProjectParams struct {
	Path    string
	InitGit bool
}
type ProjectCreateParams struct {
	ParentDir string
	Name      string
}
type ProjectCloneParams struct {
	URL       string
	ParentDir string
}
type ProjectRemoveParams struct {
	ProjectID string
}
type ProjectUpdateParams struct {
	ProjectID          string                `json:"ProjectID"`
	Name               *string               `json:"Name,omitempty"`
	Icon               *domain.ProjectIcon   `json:"Icon,omitempty"`
	ResetIcon          bool                  `json:"ResetIcon,omitempty"`
	Pinned             *bool                 `json:"Pinned,omitempty"`
	Archived           *bool                 `json:"Archived,omitempty"`
	DefaultRuntime     *string               `json:"DefaultRuntime,omitempty"`
	DefaultModel       *string               `json:"DefaultModel,omitempty"`
	DefaultEffort      *domain.EffortLevel   `json:"DefaultEffort,omitempty"`
	DefaultServiceTier *domain.ServiceTier   `json:"DefaultServiceTier,omitempty"`
	ResetModelDefaults bool                  `json:"ResetModelDefaults,omitempty"`
	WorkspaceMode      *domain.WorkspaceMode `json:"WorkspaceMode,omitempty"`
}
type CreateParams struct {
	ProjectID, Title, Runtime, Model, ProviderID string
	PermissionMode                               domain.PermissionMode
	Effort                                       domain.EffortLevel
	ModelEfforts                                 map[string]domain.EffortLevel `json:"ModelEfforts,omitempty"`
	ServiceTier                                  domain.ServiceTier
	Orchestrator                                 *domain.OrchestratorConfig `json:"Orchestrator,omitempty"`
	WorkspaceMode                                domain.WorkspaceMode       `json:"WorkspaceMode,omitempty"`
}
type TextParams struct {
	RunID       string                   `json:"RunID,omitempty"`
	ThreadID    string                   `json:"ThreadID"`
	Text        string                   `json:"Text"`
	Attachments []domain.Attachment      `json:"Attachments,omitempty"`
	Skills      []domain.SkillInvocation `json:"Skills,omitempty"`
	Delegations []domain.AgentMention    `json:"Delegations,omitempty"`
}
type RuntimeCommandsParams struct {
	Runtime     string `json:"Runtime"`
	Worktree    string `json:"Worktree,omitempty"`
	ProjectPath string `json:"ProjectPath,omitempty"`
}
type RunParams struct{ RunID string }
type PromoteRunParams struct{ RunID, Mode, ActiveRunID string }
type EditRunParams struct{ RunID, Text string }
type SteerParams = TextParams
type ApprovalParams struct{ ID, Digest, Decision string }
type HistoryParams struct {
	ThreadID string
	Before   int64
	Limit    int  `json:"Limit,omitempty"`
	MaxTurns int  `json:"MaxTurns,omitempty"`
	Compact  bool `json:"Compact,omitempty"`
}
type EntryParams struct {
	ThreadID string `json:"ThreadID,omitempty"`
	EntryID  string `json:"EntryID"`
}
type History struct {
	Entries  []domain.Entry
	HasOlder bool
}
type FileParams struct{ ThreadID, ProjectID, Path string }
type SaveParams struct{ ThreadID, ProjectID, Path, Digest, Text string }
type ArtifactParams struct{ ID string }

// DaemonAPILevel advances when newer clients need capabilities missing from older daemons.
const DaemonAPILevel = 1 // sandbox settings and guarded restart

type ConnectInfo struct {
	Version         string `json:"Version"`
	Backend         string `json:"Backend"`
	BuildID         string `json:"BuildID,omitempty"`
	ExePath         string `json:"ExePath,omitempty"`
	PID             int    `json:"PID,omitempty"`
	APILevel        int    `json:"APILevel,omitempty"`
	ActiveJobs      int    `json:"ActiveJobs,omitempty"`
	ActiveRuns      int    `json:"ActiveRuns,omitempty"`
	ActiveDAGRuns   int    `json:"ActiveDAGRuns,omitempty"`
	ActiveTerminals int    `json:"ActiveTerminals,omitempty"`
	Clients         int    `json:"Clients,omitempty"`
}

// HasWork excludes passive GUI and relay connections, which can reconnect.
func (i ConnectInfo) HasWork() bool {
	return i.ActiveRuns != 0 || i.ActiveDAGRuns != 0 || i.ActiveTerminals != 0 || i.ActiveJobs != 0
}

// DaemonBusyError means the running daemon is still serving its clients.
type DaemonBusyError struct{ Info ConnectInfo }

func (e *DaemonBusyError) Error() string {
	i := e.Info
	return fmt.Sprintf("daemon is busy (runs=%d, DAG runs=%d, terminals=%d, background jobs=%d)", i.ActiveRuns, i.ActiveDAGRuns, i.ActiveTerminals, i.ActiveJobs)
}

type PrepareRestartParams struct {
	PID     int
	BuildID string
	Force   bool
}

type EventsParams struct {
	After      int64
	WaitMillis int
	ClientKind string `json:"ClientKind,omitempty"`
}

func params[T any](req ipc.Request) (T, error) {
	var p T
	if len(req.Params) == 0 {
		return p, nil
	}
	if err := json.Unmarshal(req.Params, &p); err != nil {
		return p, fmt.Errorf("%w: %v", domain.ErrInvalid, err)
	}
	return p, nil
}

// rpcAdmitsWork reports whether an RPC can start long-lived work tracked by
// ConnectInfo.HasWork (agent runs, DAG runs, terminals, or background jobs).
// Only these handlers hold restartGate.RLock so in-flight read/query RPCs never
// starve prepareRestart's non-blocking TryLock.
func rpcAdmitsWork(method string) bool {
	switch method {
	case "run.send", "run.steer", "run.check", "run.browser", "run.promote",
		"task.delegate", "task.accept",
		"tool.subagent_start", "tool.subagent_followup",
		"dag.run.start", "dag.run.resume", "dag.run.resolve", "dag.node.launch", "dag.node.open_terminal",
		"board.launch_tern", "board.launch_dag",
		"tern.spawn", "tern.reopen", "tern.relaunch", "tern.pty.attach", "terminal.attach",
		"runtime.install", "runtime.auth.login", "runtime.auth.logout", "providers.oauth.start",
		"updater.download", "browser.install", "computer.install", "computer.update":
		return true
	default:
		return false
	}
}

func (a *App) Handle(ctx context.Context, req ipc.Request) (any, error) {
	a.touchActivity()
	if req.Method == "daemon.prepare_restart" {
		p, err := params[PrepareRestartParams](req)
		if err != nil {
			return false, err
		}
		return a.prepareRestart(ctx, p)
	}
	if rpcAdmitsWork(req.Method) {
		// An idle check and the start of new work must not pass one another.
		a.restartGate.RLock()
		defer a.restartGate.RUnlock()
		if a.restartDraining {
			return nil, fmt.Errorf("%w: daemon is restarting", domain.ErrConflict)
		}
	}
	if strings.HasPrefix(req.Method, "terminal.") {
		return a.terminal(ctx, req)
	}
	if strings.HasPrefix(req.Method, "tool.") {
		return a.tool(ctx, req)
	}
	if strings.HasPrefix(req.Method, "computer.") {
		return a.computer(ctx, req)
	}
	if strings.HasPrefix(req.Method, "browser.") {
		return a.browserRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "relay.") {
		return a.relayRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "tern.") {
		return a.ternRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "sandbox.") {
		return a.sandboxRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "judge.") {
		return a.judgeRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "board.") {
		return a.boardRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "dag.") {
		return a.dagRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "github.") {
		return a.githubRPC(ctx, req)
	}
	if strings.HasPrefix(req.Method, "updater.") {
		return a.updaterRPC(ctx, req)
	}
	switch req.Method {
	case "ping":
		return a.connectInfo(ctx)
	case "snapshot":
		p, err := params[ThreadParams](req)
		if err != nil {
			return nil, err
		}
		snap, err := a.db.SnapshotWithOptions(ctx, p.ThreadID, p.ExtraThreads, store.TimelineOptions{
			Limit:               p.Limit,
			MaxTurns:            p.MaxTurns,
			AfterSeq:            p.AfterSeq,
			SkipExtras:          p.SkipExtras,
			TimelineEventsAfter: p.TimelineEventsAfter,
			TimelineCursors:     p.TimelineCursors,
		})
		if err != nil {
			return nil, err
		}
		snap.Timeline = a.prepareTimeline(ctx, snap.Timeline, p.Compact)
		for id, extra := range snap.ExtraTimelines {
			extra.Entries = a.prepareTimeline(ctx, extra.Entries, p.Compact)
			snap.ExtraTimelines[id] = extra
		}
		if a.browserMgr != nil {
			snap.BrowserRevision = a.browserMgr.Revision()
		}
		return snap, err
	case "events":
		p, err := params[EventsParams](req)
		if err != nil {
			return nil, err
		}
		if strings.EqualFold(strings.TrimSpace(p.ClientKind), "gui") {
			release := a.beginGUIClientActivity()
			defer release()
		}
		return a.events(ctx, p.After, p.WaitMillis)
	case "history":
		p, err := params[HistoryParams](req)
		if err != nil {
			return nil, err
		}
		entries, older, err := a.db.HistoryWithOptions(p.ThreadID, p.Before, store.TimelineOptions{
			Limit:    p.Limit,
			MaxTurns: p.MaxTurns,
		})
		if err == nil {
			entries = a.prepareTimeline(ctx, entries, p.Compact)
		}
		return History{Entries: entries, HasOlder: older}, err
	case "timeline.entry":
		p, err := params[EntryParams](req)
		if err != nil {
			return nil, err
		}
		if strings.TrimSpace(p.EntryID) == "" {
			return nil, fmt.Errorf("%w: entry ID is required", domain.ErrInvalid)
		}
		entry, err := a.db.TimelineEntry(p.ThreadID, p.EntryID)
		if err != nil {
			return nil, err
		}
		return a.prepareTimeline(ctx, []domain.Entry{entry}, false)[0], nil
	case "probe":
		p, err := params[ProbeParams](req)
		if err != nil {
			return nil, err
		}
		return a.probeRuntimes(ctx, p), nil
	case "codex.quota.reset":
		p, err := params[agent.QuotaResetParams](req)
		if err != nil {
			return nil, err
		}
		return a.resetCodexQuota(ctx, p)
	case "runtime.commands":
		p, err := params[RuntimeCommandsParams](req)
		if err != nil {
			return nil, err
		}
		return a.runtimeCommands(p), nil
	case "settings.get":
		return a.settingsState(a.runtimeSettings()), nil
	case "providers.fetch_models":
		p, err := params[FetchProviderModelsParams](req)
		if err != nil {
			return nil, err
		}
		return a.fetchProviderModels(ctx, p), nil
	case "providers.test_connection":
		p, err := params[TestProviderConnectionParams](req)
		if err != nil {
			return nil, err
		}
		return a.testProviderConnection(ctx, p), nil
	case "providers.detect_magpie":
		var p DetectMagpieParams
		if len(req.Params) > 0 {
			_ = json.Unmarshal(req.Params, &p)
		}
		return a.detectLocalMagpie(ctx, p), nil
	case "providers.quotas":
		var p ProviderQuotasParams
		if len(req.Params) > 0 {
			_ = json.Unmarshal(req.Params, &p)
		}
		return a.fetchProviderQuotas(ctx, p), nil
	case "providers.oauth.status":
		var p ProviderOAuthParams
		if len(req.Params) > 0 {
			_ = json.Unmarshal(req.Params, &p)
		}
		return a.providerOAuthStatus(p), nil
	case "providers.oauth.start":
		p, err := params[ProviderOAuthStartParams](req)
		if err != nil {
			return nil, err
		}
		return a.startProviderOAuthLogin(ctx, p)
	case "providers.oauth.cancel":
		var p ProviderOAuthParams
		if len(req.Params) > 0 {
			_ = json.Unmarshal(req.Params, &p)
		}
		return a.cancelProviderOAuthLogin(p), nil
	case "providers.oauth.logout":
		var p ProviderOAuthParams
		if len(req.Params) > 0 {
			_ = json.Unmarshal(req.Params, &p)
		}
		return a.logoutProviderOAuth(ctx, p), nil
	case "extensions.get":
		p, err := params[ExtensionsQueryParams](req)
		if err != nil {
			return nil, err
		}
		return a.buildExtensionsState(a.extensionSettings(), p.Worktree, p.ProjectPath, p.IncludeHost), nil
	case "extensions.pi_market.search":
		p, err := params[PiMarketplaceSearchParams](req)
		if err != nil {
			return nil, err
		}
		return a.searchPiMarketplace(ctx, p)
	case "extensions.pi_market.check_compat":
		p, err := params[PiCompatCheckParams](req)
		if err != nil {
			return nil, err
		}
		return a.checkPiPluginCompat(ctx, p)
	case "extensions.probe_mcp":
		p, err := params[domain.MCPServerConfig](req)
		if err != nil {
			return nil, err
		}
		return a.probeMCPServer(ctx, p), nil
	case "extensions.test_hook":
		p, err := params[TestHookParams](req)
		if err != nil {
			return nil, err
		}
		return a.testExtensionHook(ctx, p), nil
	case "extensions.plugin.invoke":
		p, err := params[InvokePluginParams](req)
		if err != nil {
			return nil, err
		}
		return a.invokePlugin(ctx, p)
	case "extensions.plugin.logs":
		p, err := params[PluginLogsParams](req)
		if err != nil {
			return nil, err
		}
		return a.pluginLogs(p), nil
	case "extensions.plugin.reload":
		p, err := params[PluginReloadParams](req)
		if err != nil {
			return nil, err
		}
		return a.reloadPlugin(p), nil
	case "extensions.plugin.badges":
		p, err := params[PluginBadgesParams](req)
		if err != nil {
			return nil, err
		}
		return a.evaluatePluginBadges(ctx, p), nil
	case "extensions.skill.read":
		p, err := params[SkillContentParams](req)
		if err != nil {
			return nil, err
		}
		return a.readSkillContent(p)
	case "usage.stats":
		return a.db.UsageStats(ctx, time.Now())
	case "runtime.install.status":
		return a.installStatus(), nil
	case "runtime.auth.status":
		return a.authStatus(), nil
	case "runtime.auth.login":
		p, err := params[AuthLoginParams](req)
		if err != nil {
			return nil, err
		}
		return a.startRuntimeAuth(ctx, "login", p)
	case "runtime.auth.logout":
		p, err := params[AuthLoginParams](req)
		if err != nil {
			return nil, err
		}
		return a.startRuntimeAuth(ctx, "logout", p)
	case "runtime.auth.cancel":
		p, err := params[AuthLoginParams](req)
		if err != nil {
			return nil, err
		}
		return a.cancelRuntimeAuth(p)
	case "runtime.auth.input":
		p, err := params[AuthInputParams](req)
		if err != nil {
			return nil, err
		}
		return a.sendRuntimeAuthInput(ctx, p)
	case "files", "file", "changes", "diff":
		return a.workspace(ctx, req)
	case "git.branches":
		return a.listGitBranches(ctx, req)
	case "git.log":
		return a.listGitLog(ctx, req)
	case "git.commit.detail":
		return a.inspectGitCommit(ctx, req)
	case "git.commit.diff":
		return a.gitCommitFileDiff(ctx, req)
	case "git.sync":
		return a.runRemoteGitSync(ctx, req)
	case "artifact":
		p, err := params[ArtifactParams](req)
		if err != nil {
			return nil, err
		}
		return a.db.Artifact(p.ID)
	case "artifact.content":
		p, err := params[ArtifactParams](req)
		if err != nil {
			return nil, err
		}
		artifact, err := a.db.Artifact(p.ID)
		if err != nil {
			return nil, err
		}
		content, err := workspace.LoadArtifact(a.dataDir, artifact)
		return json.RawMessage(content), err
	case "task.get":
		p, err := params[TaskParams](req)
		if err != nil {
			return nil, err
		}
		return a.db.Task(p.ID)
	case "review.get":
		p, err := params[TaskParams](req)
		if err != nil {
			return nil, err
		}
		review, err := a.db.Review(p.ID)
		if err != nil {
			return nil, err
		}
		task, err := a.db.Task(review.TaskID)
		if err != nil {
			return nil, err
		}
		review.Stale = task.SnapshotID != review.SnapshotID || task.EvidenceID != review.EvidenceID ||
			(review.Verdict.Decision == "accepted" && task.State != domain.TaskReady && task.State != domain.TaskAccepted)
		return review, nil
	case "thread.generate_title":
		p, err := params[GenerateTitleParams](req)
		if err != nil {
			return nil, err
		}
		return a.generateThreadTitle(ctx, p)
	case "storage.stats":
		return a.storageOverview(ctx)
	case "storage.maintain":
		p, err := params[StorageMaintainParams](req)
		if err != nil {
			return nil, err
		}
		return a.runStorageMaintenance(ctx, p)
	case "shutdown":
		return a.beginShutdown(ctx, true)
	}
	if len(req.CommandID) < 8 || len(req.CommandID) > 128 {
		return nil, fmt.Errorf("%w: a stable command ID is required", domain.ErrInvalid)
	}
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	fingerprint := domain.Digest(append([]byte(req.Method+"\x00"), req.Params...))
	saved, err := a.db.ReceiptContext(ctx, req.CommandID, fingerprint)
	if saved != nil || err != nil {
		return saved, err
	}
	unlock, err := a.lockEntity(ctx, "command:"+req.CommandID)
	if err != nil {
		return nil, err
	}
	defer unlock()
	saved, err = a.db.ReceiptContext(ctx, req.CommandID, fingerprint)
	if saved != nil || err != nil {
		return saved, err
	}
	if handled, res, uerr := a.tryUnlockedMutation(ctx, req, fingerprint); handled {
		return res, uerr
	}
	return a.mutation(ctx, req, fingerprint)
}

func (a *App) events(ctx context.Context, after int64, waitMillis int) ([]domain.Event, error) {
	if after < 0 {
		return nil, domain.ErrInvalid
	}
	if waitMillis == 0 {
		waitMillis = 4000
	}
	timer := time.NewTimer(time.Duration(max(1, min(waitMillis, 4000))) * time.Millisecond)
	defer timer.Stop()
	for {
		changed := a.db.Signal()
		events, err := a.db.Events(ctx, after)
		if len(events) > 0 || err != nil {
			return events, err
		}
		select {
		case <-changed:
		case <-timer.C:
			return events, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

func (a *App) resolveWorkspaceTarget(threadID, projectID string) (domain.Thread, bool, error) {
	tid := strings.TrimSpace(threadID)
	pid := strings.TrimSpace(projectID)
	if tid != "" {
		t, err := a.db.Thread(tid)
		if err == nil {
			return t, true, nil
		}
		if pid == "" {
			return domain.Thread{}, false, err
		}
	}
	if pid != "" {
		proj, err := a.db.Project(pid)
		if err != nil {
			return domain.Thread{}, false, err
		}
		return domain.Thread{
			ID:         "cli-proj:" + proj.ID,
			ProjectID:  proj.ID,
			Title:      proj.Name,
			Worktree:   proj.Path,
			Branch:     proj.Branch,
			BaseCommit: proj.BaseCommit,
		}, false, nil
	}
	return domain.Thread{}, false, domain.ErrNotFound
}

func (a *App) workspace(ctx context.Context, req ipc.Request) (any, error) {
	p, err := params[FileParams](req)
	if err != nil {
		return nil, err
	}
	t, _, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	switch req.Method {
	case "files":
		if p.Path == "" {
			p.Path = "."
		}
		return workspace.ListFiles(t.Worktree, p.Path)
	case "file":
		return workspace.ReadFile(t.Worktree, p.Path)
	case "changes":
		return workspace.Changes(ctx, t)
	default:
		return workspace.Diff(ctx, t, p.Path)
	}
}
