package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"vortex/internal/domain"
	"vortex/internal/extensions"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
	"vortex/internal/workspace"
)

const (
	MaxInput    = 32 << 10
	concurrency = 2
)

type App struct {
	dataDir       string
	db            *store.Store
	adapters      map[string]agent.Adapter
	settings      domain.RuntimeSettings
	extensions    domain.ExtensionSettings
	cancel        context.CancelFunc
	mu            sync.Mutex
	active        map[string]chan agent.Control
	workers       sync.WaitGroup
	done          chan struct{}
	terminals     terminals
	stopping      bool
	tools         toolsState
	installer     installerState
	probeMu       sync.Mutex
	probeSaveMu   sync.Mutex
	probeCache    map[string]cachedProbe
	probeInFlight map[string]*probeCall
}

type cachedProbe struct {
	info       agent.Info
	configHash string
	updatedAt  time.Time
}

type probeCall struct {
	done       chan struct{}
	configHash string
	force      bool
	info       agent.Info
}

// ProbeParams optionally scopes a probe RPC call to a single runtime,
// forces bypassing the cache, or returns immediately with cached entries only.
type ProbeParams struct {
	Runtime    string `json:"Runtime,omitempty"`
	Force      bool   `json:"Force,omitempty"`
	CachedOnly bool   `json:"CachedOnly,omitempty"`
}

func New(ctx context.Context, dataDir string, db *store.Store, adapters map[string]agent.Adapter, cancel context.CancelFunc) (*App, error) {
	if err := db.Recover(ctx); err != nil {
		return nil, err
	}
	settings, err := LoadRuntimeSettings(dataDir)
	if err != nil {
		slog.Warn("load runtime settings, using defaults", "error", err)
		settings = domain.DefaultRuntimeSettings()
	}
	extSettings, err := extensions.LoadSettings(dataDir)
	if err != nil {
		slog.Warn("load extension settings, using defaults", "error", err)
		extSettings = domain.DefaultExtensionSettings()
	}
	a := &App{dataDir: dataDir, db: db, adapters: adapters, settings: settings, extensions: extSettings, cancel: cancel,
		active: make(map[string]chan agent.Control), done: make(chan struct{}),
		terminals:     terminals{sessions: make(map[string]*terminalSession)},
		tools:         toolsState{threadTokens: make(map[string]string), grants: make(map[string]domain.Run)},
		installer:     newInstallerState(),
		probeCache:    loadProbeCacheEntries(dataDir, settings),
		probeInFlight: make(map[string]*probeCall)}
	go a.schedule(ctx)
	return a, nil
}

func (a *App) Wait() { <-a.done }

type ThreadParams struct{ ThreadID string }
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
}
type TextParams struct {
	ThreadID    string                   `json:"ThreadID"`
	Text        string                   `json:"Text"`
	Attachments []domain.Attachment      `json:"Attachments,omitempty"`
	Skills      []domain.SkillInvocation `json:"Skills,omitempty"`
}
type RuntimeCommandsParams struct {
	Runtime     string `json:"Runtime"`
	Worktree    string `json:"Worktree,omitempty"`
	ProjectPath string `json:"ProjectPath,omitempty"`
}
type RunParams struct{ RunID string }
type EditRunParams struct{ RunID, Text string }
type SteerParams struct{ RunID, Text string }
type ApprovalParams struct{ ID, Digest, Decision string }
type HistoryParams struct {
	ThreadID string
	Before   int64
}
type History struct {
	Entries  []domain.Entry
	HasOlder bool
}
type FileParams struct{ ThreadID, Path string }
type SaveParams struct{ ThreadID, Path, Digest, Text string }
type ArtifactParams struct{ ID string }
type ConnectInfo struct{ Version, Backend string }
type EventsParams struct {
	After      int64
	WaitMillis int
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

func (a *App) Handle(ctx context.Context, req ipc.Request) (any, error) {
	if strings.HasPrefix(req.Method, "terminal.") {
		return a.terminal(ctx, req)
	}
	if strings.HasPrefix(req.Method, "tool.") {
		return a.tool(ctx, req)
	}
	switch req.Method {
	case "ping":
		return ConnectInfo{Version: "0.1.0", Backend: "vortex"}, nil
	case "snapshot":
		p, err := params[ThreadParams](req)
		if err != nil {
			return nil, err
		}
		return a.db.Snapshot(ctx, p.ThreadID)
	case "events":
		p, err := params[EventsParams](req)
		if err != nil {
			return nil, err
		}
		return a.events(ctx, p.After, p.WaitMillis)
	case "history":
		p, err := params[HistoryParams](req)
		if err != nil {
			return nil, err
		}
		entries, older, err := a.db.History(p.ThreadID, p.Before)
		return History{Entries: entries, HasOlder: older}, err
	case "probe":
		p, err := params[ProbeParams](req)
		if err != nil {
			return nil, err
		}
		return a.probeRuntimes(ctx, p), nil
	case "runtime.commands":
		p, err := params[RuntimeCommandsParams](req)
		if err != nil {
			return nil, err
		}
		return a.runtimeCommands(p), nil
	case "settings.get":
		return a.settingsState(a.runtimeSettings()), nil
	case "extensions.get":
		p, err := params[ExtensionsQueryParams](req)
		if err != nil {
			return nil, err
		}
		return a.buildExtensionsState(a.extensionSettings(), p.Worktree, p.ProjectPath, p.IncludeHost), nil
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
	case "files", "file", "changes", "diff":
		return a.workspace(ctx, req)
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
	case "shutdown":
		return a.beginShutdown(ctx, true)
	}
	if len(req.CommandID) < 8 || len(req.CommandID) > 128 {
		return nil, fmt.Errorf("%w: a stable command ID is required", domain.ErrInvalid)
	}
	// Run remote git clone outside a.mu so concurrent turns/mutations never stall during network I/O.
	if req.Method == "project.clone" {
		return a.handleProjectClone(ctx, req)
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	fingerprint := domain.Digest(append([]byte(req.Method+"\x00"), req.Params...))
	saved, err := a.db.Receipt(req.CommandID, fingerprint)
	if saved != nil || err != nil {
		return saved, err
	}
	return a.mutation(ctx, req, fingerprint)
}

func (a *App) handleProjectClone(ctx context.Context, req ipc.Request) (any, error) {
	p, err := params[ProjectCloneParams](req)
	if err != nil {
		return nil, err
	}
	fingerprint := domain.Digest(append([]byte(req.Method+"\x00"), req.Params...))
	a.mu.Lock()
	if ctx.Err() != nil {
		a.mu.Unlock()
		return nil, ctx.Err()
	}
	saved, err := a.db.Receipt(req.CommandID, fingerprint)
	a.mu.Unlock()
	if saved != nil || err != nil {
		return saved, err
	}

	ioCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	project, err := workspace.CloneRepo(ioCtx, p.URL, p.ParentDir)
	if err != nil {
		return nil, err
	}

	a.mu.Lock()
	defer a.mu.Unlock()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return a.db.Command(ctx, req.CommandID, fingerprint, func(c *store.Command) (any, error) {
		return c.Import(project, workspace.PathKey(project.Path))
	})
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

func (a *App) mutation(ctx context.Context, req ipc.Request, fingerprint string) (any, error) {
	save := func(fn func(*store.Command) (any, error)) (any, error) {
		return a.db.Command(ctx, req.CommandID, fingerprint, fn)
	}
	switch req.Method {
	case "project.import":
		p, err := params[ProjectParams](req)
		if err != nil {
			return nil, err
		}
		ioCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		var project domain.Project
		if p.InitGit {
			project, err = workspace.InitAndImport(ioCtx, p.Path)
		} else {
			project, err = workspace.Import(ioCtx, p.Path)
		}
		if err != nil {
			return nil, err
		}
		return save(func(c *store.Command) (any, error) { return c.Import(project, workspace.PathKey(project.Path)) })
	case "project.create":
		p, err := params[ProjectCreateParams](req)
		if err != nil {
			return nil, err
		}
		ioCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		project, err := workspace.CreateRepo(ioCtx, p.ParentDir, p.Name)
		if err != nil {
			return nil, err
		}
		return save(func(c *store.Command) (any, error) { return c.Import(project, workspace.PathKey(project.Path)) })
	case "project.remove":
		p, err := params[ProjectRemoveParams](req)
		if err != nil {
			return nil, err
		}
		projectID := strings.TrimSpace(p.ProjectID)
		if projectID == "" {
			return nil, fmt.Errorf("%w: project ID is required", domain.ErrInvalid)
		}
		var removedThreads []string
		res, err := save(func(c *store.Command) (any, error) {
			tids, rerr := c.RemoveProject(projectID)
			if rerr != nil {
				return nil, rerr
			}
			removedThreads = tids
			return true, nil
		})
		if err != nil {
			return nil, err
		}
		a.closeThreadTerminals(removedThreads)
		a.evictThreadSessions(removedThreads)
		a.revokeThreadTokens(removedThreads)
		return res, nil
	case "project.update":
		p, err := params[ProjectUpdateParams](req)
		if err != nil {
			return nil, err
		}
		projectID := strings.TrimSpace(p.ProjectID)
		if projectID == "" {
			return nil, fmt.Errorf("%w: project ID is required", domain.ErrInvalid)
		}
		if p.Name != nil {
			trimmed := strings.TrimSpace(*p.Name)
			if trimmed == "" || len(trimmed) > 120 {
				return nil, fmt.Errorf("%w: project name must be 1-120 characters", domain.ErrInvalid)
			}
		}
		if p.DefaultRuntime != nil {
			rt := strings.ToLower(strings.TrimSpace(*p.DefaultRuntime))
			if rt != "" {
				if _, ok := a.adapters[rt]; !ok {
					return nil, fmt.Errorf("%w: runtime %q is unavailable", domain.ErrInvalid, rt)
				}
			}
		}
		if p.DefaultModel != nil && len(strings.TrimSpace(*p.DefaultModel)) > 128 {
			return nil, domain.ErrInvalid
		}
		if p.DefaultEffort != nil && !domain.ValidEffortLevel(*p.DefaultEffort) {
			return nil, fmt.Errorf("%w: unsupported effort level %q", domain.ErrInvalid, *p.DefaultEffort)
		}
		if p.DefaultServiceTier != nil && !domain.ValidServiceTier(*p.DefaultServiceTier) {
			return nil, fmt.Errorf("%w: unsupported service tier %q", domain.ErrInvalid, *p.DefaultServiceTier)
		}
		if p.WorkspaceMode != nil && !domain.ValidWorkspaceMode(*p.WorkspaceMode) {
			return nil, fmt.Errorf("%w: unsupported workspace mode %q", domain.ErrInvalid, *p.WorkspaceMode)
		}
		if p.Icon != nil && len([]rune(strings.TrimSpace(p.Icon.Text))) > 4 {
			return nil, fmt.Errorf("%w: monogram text is too long", domain.ErrInvalid)
		}
		return save(func(c *store.Command) (any, error) {
			return c.UpdateProject(projectID, store.ProjectPatch{
				Name:               p.Name,
				Icon:               p.Icon,
				ResetIcon:          p.ResetIcon,
				Pinned:             p.Pinned,
				Archived:           p.Archived,
				DefaultRuntime:     p.DefaultRuntime,
				DefaultModel:       p.DefaultModel,
				DefaultEffort:      p.DefaultEffort,
				DefaultServiceTier: p.DefaultServiceTier,
				ResetModelDefaults: p.ResetModelDefaults,
				WorkspaceMode:      p.WorkspaceMode,
			})
		})
	case "thread.create":
		p, err := params[CreateParams](req)
		if err != nil {
			return nil, err
		}
		return a.create(ctx, req.CommandID, p, save)
	case "thread.rename":
		p, err := params[RenameThreadParams](req)
		if err != nil {
			return nil, err
		}
		return save(func(c *store.Command) (any, error) {
			return c.SetThreadTitle(p.ThreadID, p.Title, "")
		})
	case "thread.mode":
		p, err := params[ThreadModeParams](req)
		if err != nil {
			return nil, err
		}
		if !domain.ValidPermissionMode(p.PermissionMode) {
			return nil, fmt.Errorf("%w: unsupported permission mode %q", domain.ErrInvalid, p.PermissionMode)
		}
		return save(func(c *store.Command) (any, error) {
			return c.SetThreadMode(p.ThreadID, p.PermissionMode)
		})
	case "thread.config":
		p, err := params[ThreadConfigParams](req)
		if err != nil {
			return nil, err
		}
		if p.Runtime != nil {
			rt := strings.ToLower(strings.TrimSpace(*p.Runtime))
			if rt == "" {
				return nil, fmt.Errorf("%w: runtime is required", domain.ErrInvalid)
			}
			if _, ok := a.adapters[rt]; !ok {
				return nil, fmt.Errorf("%w: runtime %q is unavailable", domain.ErrInvalid, rt)
			}
		}
		if p.Model != nil && len(strings.TrimSpace(*p.Model)) > 128 {
			return nil, domain.ErrInvalid
		}
		if p.PermissionMode != nil && !domain.ValidPermissionMode(*p.PermissionMode) {
			return nil, fmt.Errorf("%w: unsupported permission mode %q", domain.ErrInvalid, *p.PermissionMode)
		}
		if p.Effort != nil && !domain.ValidEffortLevel(*p.Effort) {
			return nil, fmt.Errorf("%w: unsupported effort level %q", domain.ErrInvalid, *p.Effort)
		}
		if p.ServiceTier != nil && !domain.ValidServiceTier(*p.ServiceTier) {
			return nil, fmt.Errorf("%w: unsupported service tier %q", domain.ErrInvalid, *p.ServiceTier)
		}
		if p.Orchestrator != nil {
			if len(strings.TrimSpace(p.Orchestrator.PlannerModel)) > 128 || len(strings.TrimSpace(p.Orchestrator.ExecutorModel)) > 128 ||
				!domain.ValidEffortLevel(p.Orchestrator.PlannerEffort) || !domain.ValidEffortLevel(p.Orchestrator.ExecutorEffort) {
				return nil, fmt.Errorf("%w: invalid orchestrator settings", domain.ErrInvalid)
			}
		}
		update := store.ThreadConfigUpdate{
			Runtime: p.Runtime, Model: p.Model, Effort: p.Effort,
			PermissionMode: p.PermissionMode, ServiceTier: p.ServiceTier,
			Orchestrator:  p.Orchestrator,
			ContextWindow: p.ContextWindow,
		}
		if p.ContextWindow != nil {
			update.DefaultModel, err = a.validateContextWindow(*p.ContextWindow)
			if err != nil {
				return nil, err
			}
		} else {
			rtID := ""
			if p.Runtime != nil {
				rtID = strings.ToLower(strings.TrimSpace(*p.Runtime))
			} else if th, terr := a.db.Thread(p.ThreadID); terr == nil {
				rtID = th.Runtime
			}
			if rtID != "" {
				defM := strings.TrimSpace(a.settings.ConfigFor(rtID).Model)
				if defM == "" {
					if m, ok := domain.DefaultModel(a.cachedRuntimes(a.settings, rtID)[rtID].Models); ok {
						defM = m.ID
					}
				}
				update.DefaultModel = defM
			}
		}
		return save(func(c *store.Command) (any, error) {
			return c.UpdateThreadConfig(p.ThreadID, update)
		})
	case "settings.save":
		p, err := params[domain.RuntimeSettings](req)
		if err != nil {
			return nil, err
		}
		return a.saveSettings(p)
	case "extensions.save":
		p, err := params[domain.ExtensionSettings](req)
		if err != nil {
			return nil, err
		}
		return a.saveExtensionSettings(p, "", "", true)
	case "extensions.skill.create":
		p, err := params[CreateSkillParams](req)
		if err != nil {
			return nil, err
		}
		return a.createExtensionSkill(p)
	case "extensions.skill.import":
		p, err := params[ImportSkillParams](req)
		if err != nil {
			return nil, err
		}
		return a.importExtensionSkill(p)
	case "extensions.skill.delete":
		p, err := params[DeleteSkillParams](req)
		if err != nil {
			return nil, err
		}
		return a.deleteExtensionSkill(p)
	case "extensions.plugin.import":
		p, err := params[ImportPluginParams](req)
		if err != nil {
			return nil, err
		}
		return a.importExtensionPlugin(p)
	case "extensions.plugin.delete":
		p, err := params[DeletePluginParams](req)
		if err != nil {
			return nil, err
		}
		return a.deleteExtensionPlugin(p)
	case "extensions.skill.save_content":
		p, err := params[SkillContentParams](req)
		if err != nil {
			return nil, err
		}
		return a.saveSkillContent(p)
	case "extensions.mcp.import_json":
		p, err := params[ImportMCPJSONParams](req)
		if err != nil {
			return nil, err
		}
		return a.importMCPJSON(p)
	case "runtime.install":
		p, err := params[InstallParams](req)
		if err != nil {
			return nil, err
		}
		return a.startInstall(ctx, p)
	case "runtime.install.cancel":
		p, err := params[InstallParams](req)
		if err != nil {
			return nil, err
		}
		return a.cancelInstall(p)
	case "task.delegate":
		p, err := params[DelegateParams](req)
		if err != nil {
			return nil, err
		}
		return a.delegate(ctx, req.CommandID, p, save)
	case "task.accept":
		p, err := params[TaskParams](req)
		if err != nil {
			return nil, err
		}
		return a.acceptTask(ctx, p.ID, save)
	case "draft.save", "run.send", "run.check":
		p, err := params[TextParams](req)
		if err != nil {
			return nil, err
		}
		var atts []domain.Attachment
		var skills []domain.SkillInvocation
		if req.Method == "run.send" && len(p.Attachments) > 0 {
			if len(p.Attachments) > 10 {
				return nil, fmt.Errorf("%w: too many attachments (max 10)", domain.ErrInvalid)
			}
			for _, a := range p.Attachments {
				a.Path = strings.TrimSpace(a.Path)
				if a.Path == "" {
					continue
				}
				if strings.TrimSpace(a.Name) == "" {
					a.Name = filepath.Base(a.Path)
				}
				atts = append(atts, a)
			}
		}
		if req.Method == "run.send" && len(p.Skills) > 0 {
			if len(p.Skills) > 10 {
				return nil, fmt.Errorf("%w: too many skills (max 10)", domain.ErrInvalid)
			}
			seenSk := make(map[string]struct{}, len(p.Skills))
			for _, sk := range p.Skills {
				sk.Name = strings.TrimLeft(strings.TrimSpace(sk.Name), "/$")
				sk.Path = strings.TrimSpace(sk.Path)
				if sk.Name == "" {
					continue
				}
				key := strings.ToLower(sk.Name)
				if _, dup := seenSk[key]; dup {
					continue
				}
				seenSk[key] = struct{}{}
				skills = append(skills, sk)
			}
		}
		if len(p.Text) > MaxInput || (req.Method != "draft.save" && strings.TrimSpace(p.Text) == "" && len(atts) == 0 && len(skills) == 0) {
			return nil, fmt.Errorf("%w: message is empty or exceeds %d KiB", domain.ErrInvalid, MaxInput>>10)
		}
		return save(func(c *store.Command) (any, error) {
			switch req.Method {
			case "draft.save":
				return c.Draft(p.ThreadID, p.Text)
			case "run.check":
				return c.Enqueue(p.ThreadID, p.Text, "check", false)
			default:
				return c.EnqueueWithAttachmentsAndSkills(p.ThreadID, p.Text, "agent", true, atts, skills)
			}
		})
	case "run.browser":
		p, err := params[BrowserParams](req)
		if err != nil {
			return nil, err
		}
		if err := p.Spec.Validate(); err != nil {
			return nil, err
		}
		raw, err := json.Marshal(p.Spec)
		if err != nil {
			return nil, err
		}
		return save(func(c *store.Command) (any, error) { return c.Enqueue(p.ThreadID, string(raw), "browser", false) })
	case "run.cancel", "run.reconcile":
		p, err := params[RunParams](req)
		if err != nil {
			return nil, err
		}
		return a.changeRun(req.Method, p.RunID, save)
	case "run.edit":
		p, err := params[EditRunParams](req)
		if err != nil || len(p.Text) > MaxInput || strings.TrimSpace(p.Text) == "" {
			return nil, fmt.Errorf("%w: message is empty or exceeds %d KiB", domain.ErrInvalid, MaxInput>>10)
		}
		return save(func(c *store.Command) (any, error) {
			return c.EditQueued(p.RunID, p.Text)
		})
	case "run.promote":
		p, err := params[RunParams](req)
		if err != nil || strings.TrimSpace(p.RunID) == "" {
			return nil, domain.ErrInvalid
		}
		return a.promoteRun(req.CommandID, p.RunID, save)
	case "run.steer":
		p, err := params[SteerParams](req)
		if err != nil || len(p.Text) > MaxInput || strings.TrimSpace(p.Text) == "" {
			return nil, domain.ErrInvalid
		}
		control := a.active[p.RunID]
		if control == nil || len(control) >= cap(control)-1 {
			return nil, domain.ErrConflict
		}
		id := domain.Digest([]byte("steer/" + req.CommandID))[:24]
		out, err := save(func(c *store.Command) (any, error) { return c.Steer(p.RunID, id, p.Text) })
		if err == nil {
			control <- agent.Control{Kind: "steer", ID: id, Text: p.Text}
		}
		return out, err
	case "approval.decide":
		p, err := params[ApprovalParams](req)
		if err != nil {
			return nil, err
		}
		validDecision := p.Decision == "accept" || p.Decision == "acceptForSession" || p.Decision == "decline"
		if !validDecision && strings.HasPrefix(p.Decision, "answer:") {
			payload := strings.TrimPrefix(p.Decision, "answer:")
			validDecision = len(payload) <= 64<<10 && json.Valid([]byte(payload))
		}
		if !validDecision {
			return nil, domain.ErrInvalid
		}
		return a.decide(p, save)
	case "file.save":
		p, err := params[SaveParams](req)
		if err != nil {
			return nil, err
		}
		return a.saveFile(p, save)
	default:
		return nil, fmt.Errorf("%w: unknown method %q", domain.ErrInvalid, req.Method)
	}
}

type commitCommand = func(func(*store.Command) (any, error)) (any, error)

func (a *App) create(ctx context.Context, commandID string, p CreateParams, commit commitCommand) (any, error) {
	p.Title = strings.TrimSpace(p.Title)
	p.Runtime = strings.ToLower(strings.TrimSpace(p.Runtime))
	if p.Runtime == "" {
		p.Runtime = "codex"
	}
	if _, ok := a.adapters[p.Runtime]; !ok {
		return nil, fmt.Errorf("%w: runtime %q is unavailable", domain.ErrInvalid, p.Runtime)
	}
	if len(p.Title) > 240 || len(p.Model) > 128 || len(p.ProviderID) > 200 {
		return nil, domain.ErrInvalid
	}
	project, err := a.db.Project(p.ProjectID)
	if err != nil {
		return nil, err
	}
	if p.ProviderID != "" {
		// Resuming in a newly allocated directory would silently move the
		// provider conversation. Existing sessions resume from their saved binding.
		return nil, fmt.Errorf("%w: open the existing session to resume its provider ID", domain.ErrInvalid)
	}
	if !domain.ValidPermissionMode(p.PermissionMode) {
		return nil, fmt.Errorf("%w: unsupported permission mode %q", domain.ErrInvalid, p.PermissionMode)
	}
	if !domain.ValidEffortLevel(p.Effort) {
		return nil, fmt.Errorf("%w: unsupported effort level %q", domain.ErrInvalid, p.Effort)
	}
	if !domain.ValidServiceTier(p.ServiceTier) {
		return nil, fmt.Errorf("%w: unsupported service tier %q", domain.ErrInvalid, p.ServiceTier)
	}
	if p.Orchestrator != nil {
		if len(strings.TrimSpace(p.Orchestrator.PlannerModel)) > 128 || len(strings.TrimSpace(p.Orchestrator.ExecutorModel)) > 128 ||
			!domain.ValidEffortLevel(p.Orchestrator.PlannerEffort) || !domain.ValidEffortLevel(p.Orchestrator.ExecutorEffort) {
			return nil, fmt.Errorf("%w: invalid orchestrator settings", domain.ErrInvalid)
		}
	}
	if p.Title == "" {
		p.Title = project.Name
	}
	rtCfg := a.settings.ConfigFor(p.Runtime)
	model := strings.TrimSpace(p.Model)
	if model == "" && project.DefaultModel != "" && (project.DefaultRuntime == "" || project.DefaultRuntime == p.Runtime) {
		model = project.DefaultModel
	}
	mode := domain.EffectiveMode(p.PermissionMode, rtCfg.Mode)
	effIn := p.Effort
	if effIn == domain.EffortDefault && project.DefaultEffort != domain.EffortDefault && (project.DefaultRuntime == "" || project.DefaultRuntime == p.Runtime) {
		effIn = project.DefaultEffort
	}
	effort := domain.EffectiveEffort(effIn, rtCfg.Effort)
	var tier domain.ServiceTier
	if p.Runtime == "codex" {
		tierIn := p.ServiceTier
		if tierIn == domain.TierDefault && project.DefaultServiceTier != domain.TierDefault && (project.DefaultRuntime == "" || project.DefaultRuntime == "codex") {
			tierIn = project.DefaultServiceTier
		}
		tier = domain.EffectiveServiceTier(tierIn, rtCfg.ServiceTier)
	}
	var modelEfforts map[string]domain.EffortLevel
	if len(p.ModelEfforts) > 0 {
		modelEfforts = make(map[string]domain.EffortLevel, len(p.ModelEfforts))
		for rawK, rawV := range p.ModelEfforts {
			rtPart, modPart, ok := strings.Cut(rawK, "/")
			if !ok || !domain.ValidEffortLevel(rawV) {
				continue
			}
			if k := domain.ModelEffortKey(rtPart, modPart); k != "" {
				modelEfforts[k] = domain.NormalizeEffortLevel(rawV)
			}
		}
	}
	if k := domain.ModelEffortKey(p.Runtime, model); k != "" {
		if modelEfforts == nil {
			modelEfforts = make(map[string]domain.EffortLevel)
		}
		modelEfforts[k] = effort
	}
	var orchCfg *domain.OrchestratorConfig
	if p.Runtime == "agy" {
		orchCfg = domain.EffectiveOrchestratorConfig(p.Orchestrator, rtCfg.Orchestrator)
	}
	t := domain.Thread{ID: domain.Digest([]byte("worktree/" + commandID))[:24],
		ProjectID: project.ID, Title: p.Title, Runtime: p.Runtime, Model: model,
		PermissionMode: mode, Effort: effort, ModelEfforts: modelEfforts, ServiceTier: tier,
		Orchestrator: orchCfg}
	ioCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := workspace.Prepare(ioCtx, a.dataDir, project, &t); err != nil {
		return nil, err
	}
	return commit(func(c *store.Command) (any, error) { return c.CreateThread(t) })
}

func (a *App) changeRun(method, id string, commit commitCommand) (any, error) {
	var r domain.Run
	result, err := commit(func(c *store.Command) (any, error) {
		var err error
		if method == "run.reconcile" {
			return c.Reconcile(id)
		}
		r, err = c.Cancel(id)
		return r, err
	})
	if err == nil && r.State == domain.Cancelling {
		if controls := a.active[id]; controls != nil {
			offer(controls, agent.Control{Kind: "cancel"})
		}
	}
	return result, err
}

func (a *App) promoteRun(commandID, queuedRunID string, commit commitCommand) (any, error) {
	q, err := a.db.Run(queuedRunID)
	if err != nil {
		return nil, err
	}
	if q.State != domain.Queued || q.Kind != "agent" || q.TaskID != "" {
		return nil, fmt.Errorf("%w: queued message is no longer pending", domain.ErrConflict)
	}
	t, err := a.db.Thread(q.ThreadID)
	if err != nil {
		return nil, err
	}

	// If Codex has a live running turn on this thread, atomically promote the queued
	// message straight into an in-flight mid-turn steer without interrupting the turn.
	if active, err := a.db.ActiveRun(q.ThreadID); err == nil &&
		active.State == domain.Running && active.ProviderID != "" &&
		active.Kind == "agent" && t.Runtime == "codex" && t.TaskID == "" {
		if control := a.active[active.ID]; control != nil && len(control) < cap(control)-1 {
			steerID := domain.Digest([]byte("promote-steer/" + commandID))[:24]
			var res store.PromoteResult
			out, err := commit(func(c *store.Command) (any, error) {
				var perr error
				res, perr = c.PromoteToSteer(queuedRunID, active.ID, steerID)
				return res, perr
			})
			if err == nil && res.Mode == "steer" {
				control <- agent.Control{Kind: "steer", ID: res.SteerID, Text: res.Text}
			}
			return out, err
		}
	}

	// Otherwise reorder the queued message to the very front and interrupt any active turn
	// so the scheduler immediately dispatches this message next.
	var res store.PromoteResult
	out, err := commit(func(c *store.Command) (any, error) {
		var perr error
		res, perr = c.PromoteToFront(queuedRunID)
		return res, perr
	})
	if err == nil && res.InterruptedRunID != "" {
		if controls := a.active[res.InterruptedRunID]; controls != nil {
			offer(controls, agent.Control{Kind: "cancel"})
		}
	}
	return out, err
}

func offer(ch chan agent.Control, c agent.Control) bool {
	select {
	case ch <- c:
		return true
	default:
		return false
	}
}

func (a *App) decide(p ApprovalParams, commit commitCommand) (any, error) {
	approval, err := a.db.Approval(p.ID)
	if err != nil {
		return nil, err
	}
	controls := a.active[approval.RunID]
	if controls == nil || len(controls) >= cap(controls)-1 {
		return nil, domain.ErrConflict
	}
	result, err := commit(func(c *store.Command) (any, error) { return c.Decide(p.ID, p.Digest, p.Decision) })
	if err == nil {
		controls <- agent.Control{Kind: "approval", ID: p.ID, Decision: p.Decision}
	}
	return result, err
}

func (a *App) saveFile(p SaveParams, commit commitCommand) (any, error) {
	t, err := a.db.Thread(p.ThreadID)
	if err != nil {
		return nil, err
	}
	locked, err := a.db.IsLeased(t.Worktree)
	if err != nil {
		return nil, err
	}
	if locked {
		return nil, fmt.Errorf("%w: the worktree is in use by a run", domain.ErrConflict)
	}
	file, err := workspace.SaveFile(t.Worktree, p.Path, p.Digest, p.Text)
	if err != nil {
		return nil, err
	}
	return commit(func(c *store.Command) (any, error) {
		_, err := c.FileSaved(t.ID)
		return file, err
	})
}

func (a *App) workspace(ctx context.Context, req ipc.Request) (any, error) {
	p, err := params[FileParams](req)
	if err != nil {
		return nil, err
	}
	t, err := a.db.Thread(p.ThreadID)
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
		changes, err := workspace.Changes(ctx, t)
		if err != nil {
			return nil, err
		}
		for _, change := range changes {
			if change.Path == p.Path {
				return workspace.Diff(ctx, t, change)
			}
		}
		return nil, domain.ErrNotFound
	}
}

func ProbeAll(ctx context.Context, adapters map[string]agent.Adapter) map[string]agent.Info {
	out := make(map[string]agent.Info)
	var workers sync.WaitGroup
	var mu sync.Mutex
	for key, adapter := range adapters {
		workers.Go(func() {
			info := adapter.Probe(ctx)
			mu.Lock()
			out[key] = info
			mu.Unlock()
		})
	}
	workers.Wait()
	return out
}

func (a *App) schedule(ctx context.Context) {
	defer close(a.done)
	defer a.closeAdapters()
	defer a.closeTerminals()
	defer a.cancelInstalls()
	defer a.workers.Wait()
	wakeup := make(chan struct{}, 1)
	for ctx.Err() == nil {
		changed := a.db.Signal()
		a.mu.Lock()
		if !a.stopping && len(a.active) < concurrency {
			run, thread, err := a.db.Claim(ctx)
			if err == nil {
				controls := make(chan agent.Control, 16)
				a.active[run.ID] = controls
				a.workers.Go(func() {
					a.execute(ctx, thread, run, controls)
					a.mu.Lock()
					delete(a.active, run.ID)
					a.mu.Unlock()
					select {
					case wakeup <- struct{}{}:
					default:
					}
				})
				a.mu.Unlock()
				continue
			}
			if !errors.Is(err, domain.ErrNotFound) && ctx.Err() == nil {
				slog.Error("claim", "error", err)
			}
		}
		a.mu.Unlock()
		select {
		case <-changed:
		case <-wakeup:
		case <-time.After(2 * time.Second):
		case <-ctx.Done():
		}
	}
}

func (a *App) isStopping() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.stopping
}

func (a *App) closeAdapters() {
	for _, ad := range a.adapters {
		if sm, ok := ad.(agent.SessionManager); ok {
			_ = sm.Close()
		}
	}
}

func (a *App) evictThreadSessions(threadIDs []string) {
	if len(threadIDs) == 0 {
		return
	}
	for _, ad := range a.adapters {
		if sm, ok := ad.(agent.SessionManager); ok {
			for _, tid := range threadIDs {
				sm.EvictThread(tid)
			}
		}
	}
}

func (a *App) RequestShutdown() {
	_, _ = a.beginShutdown(context.Background(), false)
}

func (a *App) beginShutdown(_ context.Context, waitForIPC bool) (bool, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.stopping {
		return true, nil
	}
	a.stopping = true
	hasActive := len(a.active) > 0
	for id, controls := range a.active {
		cmdCtx, cancel := context.WithTimeout(context.Background(), time.Second)
		_, err := a.db.Command(cmdCtx, domain.ID(), "shutdown", func(c *store.Command) (any, error) {
			return c.Cancel(id)
		})
		cancel()
		if err == nil {
			offer(controls, agent.Control{Kind: "cancel"})
		}
	}
	go func() {
		if waitForIPC {
			// Allow the shutdown IPC reply to flush before closing the listener.
			time.Sleep(25 * time.Millisecond)
		}
		if hasActive {
			// Give active runtimes a brief window to confirm clean interruption
			// before cancelling ctx (which immediately kills child process groups).
			start := time.Now()
			for time.Since(start) < 1200*time.Millisecond {
				a.mu.Lock()
				count := len(a.active)
				a.mu.Unlock()
				if count == 0 {
					break
				}
				time.Sleep(50 * time.Millisecond)
			}
		}
		a.cancel()
	}()
	return true, nil
}
