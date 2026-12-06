package app

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

func (a *App) tryUnlockedMutation(ctx context.Context, req ipc.Request, fingerprint string) (bool, any, error) {
	save := func(fn func(*store.Command) (any, error)) (any, error) {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if saved, rerr := a.db.ReceiptContext(ctx, req.CommandID, fingerprint); saved != nil || rerr != nil {
			return saved, rerr
		}
		return a.db.Command(ctx, req.CommandID, fingerprint, fn)
	}
	checkSaved := func() (any, bool, error) {
		if ctx.Err() != nil {
			return nil, true, ctx.Err()
		}
		saved, rerr := a.db.ReceiptContext(ctx, req.CommandID, fingerprint)
		if saved != nil || rerr != nil {
			return saved, true, rerr
		}
		return nil, false, nil
	}

	switch req.Method {
	case "project.clone":
		res, err := a.handleProjectClone(ctx, req, fingerprint)
		return true, res, err

	case "project.import":
		p, err := params[ProjectParams](req)
		if err != nil {
			return true, nil, err
		}
		unlock, err := a.lockEntity(ctx, "project-path:"+canonicalPathKey(p.Path))
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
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
			return true, nil, err
		}
		res, err := save(func(c *store.Command) (any, error) { return c.Import(project, workspace.PathKey(project.Path)) })
		return true, res, err

	case "project.create":
		p, err := params[ProjectCreateParams](req)
		if err != nil {
			return true, nil, err
		}
		unlock, err := a.lockEntity(ctx, "project-path:"+canonicalPathKey(filepath.Join(p.ParentDir, p.Name)))
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		ioCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		project, err := workspace.CreateRepo(ioCtx, p.ParentDir, p.Name)
		if err != nil {
			return true, nil, err
		}
		res, err := save(func(c *store.Command) (any, error) { return c.Import(project, workspace.PathKey(project.Path)) })
		return true, res, err

	case "project.remove":
		p, err := params[ProjectRemoveParams](req)
		if err != nil {
			return true, nil, err
		}
		projectID := strings.TrimSpace(p.ProjectID)
		if projectID == "" {
			return true, nil, fmt.Errorf("%w: project ID is required", domain.ErrInvalid)
		}
		unlock, err := a.lockEntity(ctx, "project:"+projectID)
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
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
			return true, nil, err
		}
		a.closeThreadTerminals(removedThreads)
		a.evictThreadSessions(removedThreads)
		a.revokeThreadTokens(removedThreads)
		a.removeThreadArchives(removedThreads)
		_, _ = a.gcOrphanArtifacts()
		if a.browserMgr != nil {
			for _, threadID := range append(removedThreads, "cli-proj:"+projectID) {
				for _, tab := range a.browserMgr.ListTabs(threadID) {
					_ = a.browserMgr.CloseTab(tab.Snapshot.TabID)
				}
			}
		}
		return true, res, nil

	case "thread.create":
		p, err := params[CreateParams](req)
		if err != nil {
			return true, nil, err
		}
		unlock, err := a.lockEntity(ctx, "thread-create:"+req.CommandID)
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		res, err := a.create(ctx, req.CommandID, p, save)
		return true, res, err

	case "thread.archive":
		p, err := params[ArchiveThreadParams](req)
		if err != nil {
			return true, nil, err
		}
		res, err := a.archiveThread(ctx, p)
		return true, res, err

	case "thread.unarchive":
		p, err := params[UnarchiveThreadParams](req)
		if err != nil {
			return true, nil, err
		}
		res, err := a.unarchiveThread(ctx, p.ThreadID)
		return true, res, err

	case "thread.delete":
		p, err := params[DeleteThreadParams](req)
		if err != nil {
			return true, nil, err
		}
		tid := strings.TrimSpace(p.ThreadID)
		if tid == "" {
			return true, nil, fmt.Errorf("%w: thread ID is required", domain.ErrInvalid)
		}
		unlock, err := a.lockEntity(ctx, "thread:"+tid)
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		var delRes store.DeleteThreadResult
		res, err := save(func(c *store.Command) (any, error) {
			dr, derr := c.DeleteThread(tid)
			if derr != nil {
				return nil, derr
			}
			delRes = dr
			return true, nil
		})
		if err != nil {
			return true, nil, err
		}
		a.closeThreadTerminals([]string{tid})
		a.evictThreadSessions([]string{tid})
		a.revokeThreadTokens([]string{tid})
		a.removeThreadArchives([]string{tid})
		if len(delRes.NativeSessions) > 0 {
			a.reclaimNativeSessions(delRes.NativeSessions)
		}
		_, _ = a.gcOrphanArtifacts()
		if a.browserMgr != nil {
			for _, tab := range a.browserMgr.ListTabs(tid) {
				_ = a.browserMgr.CloseTab(tab.Snapshot.TabID)
			}
		}
		return true, res, nil

	case "settings.save":
		p, err := params[domain.RuntimeSettings](req)
		if err != nil {
			return true, nil, err
		}
		unlock, err := a.lockEntity(ctx, "settings")
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		res, err := a.saveSettings(p)
		return true, res, err

	case "extensions.save",
		"extensions.skill.create",
		"extensions.skill.import",
		"extensions.skill.delete",
		"extensions.plugin.import",
		"extensions.plugin.install_pi",
		"extensions.plugin.update_pi",
		"extensions.plugin.create_script",
		"extensions.plugin.delete",
		"extensions.skill.save_content",
		"extensions.mcp.import_json":
		unlock, err := a.lockEntity(ctx, "extensions")
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		res, err := a.handleExtensionMutation(ctx, req)
		return true, res, err

	case "runtime.install":
		p, err := params[InstallParams](req)
		if err != nil {
			return true, nil, err
		}
		res, err := a.startInstall(ctx, p)
		return true, res, err

	case "runtime.install.cancel":
		p, err := params[InstallParams](req)
		if err != nil {
			return true, nil, err
		}
		res, err := a.cancelInstall(p)
		return true, res, err

	case "task.delegate":
		p, err := params[DelegateParams](req)
		if err != nil {
			return true, nil, err
		}
		unlock, err := a.lockEntity(ctx, "task-delegate:"+req.CommandID)
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		res, err := a.delegate(ctx, req.CommandID, p, save)
		return true, res, err

	case "task.accept":
		p, err := params[TaskParams](req)
		if err != nil {
			return true, nil, err
		}
		unlock, err := a.lockEntity(ctx, "task:"+strings.TrimSpace(p.ID))
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		res, err := a.acceptTask(ctx, p.ID, save)
		return true, res, err

	case "file.save":
		p, err := params[SaveParams](req)
		if err != nil {
			return true, nil, err
		}
		t, _, terr := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
		if terr != nil {
			return true, nil, terr
		}
		unlock, err := a.lockEntity(ctx, "worktree:"+canonicalPathKey(t.Worktree))
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		res, err := a.saveFile(p, save)
		return true, res, err

	case "git.checkout":
		p, err := params[GitCheckoutParams](req)
		if err != nil {
			return true, nil, err
		}
		t, _, terr := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
		if terr != nil {
			return true, nil, terr
		}
		unlock, err := a.lockEntity(ctx, "worktree:"+canonicalPathKey(t.Worktree))
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		res, err := a.checkoutGitBranch(ctx, p, save)
		return true, res, err

	case "git.action":
		p, err := params[GitActionParams](req)
		if err != nil {
			return true, nil, err
		}
		t, _, terr := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
		if terr != nil {
			return true, nil, terr
		}
		unlock, err := a.lockEntity(ctx, "worktree:"+canonicalPathKey(t.Worktree))
		if err != nil {
			return true, nil, err
		}
		defer unlock()
		if saved, done, rerr := checkSaved(); done {
			return true, saved, rerr
		}
		res, err := a.runGitAction(ctx, p, save)
		return true, res, err

	}
	return false, nil, nil
}

func (a *App) handleExtensionMutation(ctx context.Context, req ipc.Request) (any, error) {
	switch req.Method {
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
	case "extensions.plugin.install_pi":
		p, err := params[InstallPiPluginParams](req)
		if err != nil {
			return nil, err
		}
		return a.installPiExtensionPlugin(ctx, p)
	case "extensions.plugin.update_pi":
		p, err := params[UpdatePiPluginParams](req)
		if err != nil {
			return nil, err
		}
		return a.updatePiExtensionPlugin(ctx, p)
	case "extensions.plugin.create_script":
		p, err := params[CreateScriptPluginParams](req)
		if err != nil {
			return nil, err
		}
		return a.createScriptPlugin(p)
	case "extensions.plugin.delete":
		p, err := params[DeletePluginParams](req)
		if err != nil {
			return nil, err
		}
		return a.deleteExtensionPlugin(ctx, p)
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
	default:
		return nil, fmt.Errorf("%w: unknown extension method %q", domain.ErrInvalid, req.Method)
	}
}

func (a *App) handleProjectClone(ctx context.Context, req ipc.Request, fingerprint string) (any, error) {
	p, err := params[ProjectCloneParams](req)
	if err != nil {
		return nil, err
	}
	unlock, err := a.lockEntity(ctx, "project-clone:"+strings.TrimSpace(p.URL)+"\x00"+canonicalPathKey(p.ParentDir))
	if err != nil {
		return nil, err
	}
	defer unlock()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	saved, err := a.db.ReceiptContext(ctx, req.CommandID, fingerprint)
	if saved != nil || err != nil {
		return saved, err
	}

	ioCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	project, err := workspace.CloneRepo(ioCtx, p.URL, p.ParentDir)
	if err != nil {
		return nil, err
	}

	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return a.db.Command(ctx, req.CommandID, fingerprint, func(c *store.Command) (any, error) {
		return c.Import(project, workspace.PathKey(project.Path))
	})
}

func (a *App) mutation(ctx context.Context, req ipc.Request, fingerprint string) (any, error) {
	save := func(fn func(*store.Command) (any, error)) (any, error) {
		return a.db.Command(ctx, req.CommandID, fingerprint, fn)
	}
	switch req.Method {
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
				settings := a.runtimeSettings()
				defM := strings.TrimSpace(settings.ConfigFor(rtID).Model)
				if defM == "" {
					if m, ok := domain.DefaultModel(a.cachedRuntimes(settings, rtID)[rtID].Models); ok {
						defM = m.ID
					}
				}
				update.DefaultModel = defM
			}
		}
		return save(func(c *store.Command) (any, error) {
			return c.UpdateThreadConfig(p.ThreadID, update)
		})
	case "draft.save", "run.send", "run.steer", "run.check":
		p, err := params[TextParams](req)
		if err != nil {
			return nil, err
		}
		message := req.Method == "run.send" || req.Method == "run.steer"
		var atts []domain.Attachment
		var skills []domain.SkillInvocation
		var delegations []domain.AgentMention
		if message && len(p.Attachments) > 0 {
			atts, err = normalizeMessageAttachments(p.Attachments)
			if err != nil {
				return nil, err
			}
		}
		if message && len(p.Skills) > 0 {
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
		if (message || req.Method == "draft.save") && len(p.Delegations) > 0 {
			if len(p.Delegations) > 6 {
				return nil, fmt.Errorf("%w: too many delegated agents (max 6)", domain.ErrInvalid)
			}
			for _, d := range p.Delegations {
				rtID := domain.ResolveAgentMentionAlias(d.Agent)
				if rtID == "" {
					continue
				}
				modelStr := strings.Join(strings.Fields(strings.TrimSpace(d.Model)), " ")
				if len(modelStr) > 160 {
					modelStr = truncateRunes(modelStr, 160)
				}
				idStr := strings.TrimSpace(d.ID)
				if len(idStr) > 32 {
					idStr = idStr[:32]
				}
				var ro *bool
				if d.ReadOnly != nil {
					v := *d.ReadOnly
					ro = &v
				}
				delegations = append(delegations, domain.AgentMention{
					ID:       idStr,
					Agent:    rtID,
					Model:    modelStr,
					Effort:   domain.NormalizeEffortLevel(d.Effort),
					ReadOnly: ro,
				})
			}
		}
		if len(p.Text) > MaxInput || (req.Method != "draft.save" && strings.TrimSpace(p.Text) == "" && len(atts) == 0 && len(skills) == 0 && len(delegations) == 0) {
			return nil, fmt.Errorf("%w: message is empty or exceeds %d KiB", domain.ErrInvalid, MaxInput>>10)
		}
		if req.Method == "run.steer" {
			unlock, err := a.lockEntity(ctx, "run:"+p.RunID)
			if err != nil {
				return nil, err
			}
			defer unlock()
			control := a.activeControls(p.RunID)
			if control == nil || len(control) >= cap(control)-1 {
				return nil, domain.ErrConflict
			}
			r, err := a.db.Run(p.RunID)
			if err != nil {
				return nil, err
			}
			t, err := a.db.Thread(r.ThreadID)
			if err != nil {
				return nil, err
			}
			msg := domain.Run{Input: p.Text, Attachments: atts, Skills: skills, Delegations: delegations}
			id := domain.Digest([]byte("steer/" + req.CommandID))[:24]
			out, err := save(func(c *store.Command) (any, error) { return c.Steer(r.ID, id, msg) })
			if err == nil {
				offer(control, a.steerControl(t, id, msg))
			}
			return out, err
		}
		if req.Method == "run.send" || req.Method == "run.check" {
			unlock, err := a.lockEntity(ctx, "thread:"+strings.TrimSpace(p.ThreadID))
			if err != nil {
				return nil, err
			}
			defer unlock()
			if th, terr := a.db.Thread(p.ThreadID); terr == nil && (th.Archived || th.StorageTier == domain.StorageTierArchived) {
				if _, uerr := a.db.UnarchiveThread(ctx, p.ThreadID); uerr != nil {
					return nil, fmt.Errorf("restore archived session: %w", uerr)
				}
			}
		}
		if req.Method == "run.send" && len(delegations) > 0 {
			if th, err := a.db.Thread(p.ThreadID); err == nil {
				if strings.EqualFold(th.Runtime, "claude") && domain.EffectiveMode(th.PermissionMode, a.runtimeConfig("claude").Mode) == domain.ModeApprovalRequired {
					return nil, fmt.Errorf("%w: Claude approval-required (plan) mode disables workspace MCP tools and cannot run delegated subagents; switch to Auto, Accept Edits, or Full Access mode", domain.ErrInvalid)
				}
			}
		}
		return save(func(c *store.Command) (any, error) {
			switch req.Method {
			case "draft.save":
				return c.DraftWithDelegations(p.ThreadID, p.Text, delegations)
			case "run.check":
				return c.Enqueue(p.ThreadID, p.Text, "check", false)
			default:
				return c.EnqueueWithMedia(p.ThreadID, p.Text, "agent", true, atts, skills, delegations)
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
		if err != nil || len(p.Text) > MaxInput {
			return nil, fmt.Errorf("%w: message is empty or exceeds %d KiB", domain.ErrInvalid, MaxInput>>10)
		}
		if strings.TrimSpace(p.Text) == "" {
			q, qerr := a.db.Run(p.RunID)
			if qerr != nil || (len(q.Delegations) == 0 && len(q.Attachments) == 0 && len(q.Skills) == 0) {
				return nil, fmt.Errorf("%w: message is empty or exceeds %d KiB", domain.ErrInvalid, MaxInput>>10)
			}
		}
		return save(func(c *store.Command) (any, error) {
			return c.EditQueued(p.RunID, p.Text)
		})
	case "run.promote":
		p, err := params[PromoteRunParams](req)
		if err != nil || strings.TrimSpace(p.RunID) == "" {
			return nil, domain.ErrInvalid
		}
		return a.promoteRun(ctx, req.CommandID, p, save)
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
		return a.decide(ctx, p, save)
	default:
		return nil, fmt.Errorf("%w: unknown method %q", domain.ErrInvalid, req.Method)
	}
}

func normalizeMessageAttachments(attachments []domain.Attachment) ([]domain.Attachment, error) {
	var atts []domain.Attachment
	if len(attachments) > 10 {
		return nil, fmt.Errorf("%w: too many attachments (max 10)", domain.ErrInvalid)
	}
	for _, a := range attachments {
		a.Path = strings.TrimSpace(a.Path)
		if a.Path == "" {
			continue
		}
		if strings.TrimSpace(a.Name) == "" {
			a.Name = filepath.Base(a.Path)
		}
		atts = append(atts, a)
	}
	return atts, nil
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
	if !domain.ValidWorkspaceMode(p.WorkspaceMode) {
		return nil, fmt.Errorf("%w: unsupported workspace mode %q", domain.ErrInvalid, p.WorkspaceMode)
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
	rtSettings := a.runtimeSettings()
	rtCfg := rtSettings.ConfigFor(p.Runtime)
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
	if domain.RuntimeSupportsSpeed(p.Runtime) {
		tierIn := domain.NormalizeServiceTier(p.ServiceTier)
		if tierIn == domain.TierDefault && project.DefaultServiceTier != domain.TierDefault && (project.DefaultRuntime == "" || project.DefaultRuntime == p.Runtime) {
			tierIn = project.DefaultServiceTier
		}
		tier = domain.EffectiveServiceTier(a.sessionServiceTier(rtSettings, p.Runtime, model, tierIn), domain.TierStandard)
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
	if p.WorkspaceMode != "" {
		project.WorkspaceMode = domain.NormalizeWorkspaceMode(p.WorkspaceMode)
	}
	var threadWS domain.WorkspaceMode
	if project.EffectiveWorkspaceMode() == domain.WorkspaceWorktree {
		threadWS = domain.WorkspaceWorktree
	}
	t := domain.Thread{ID: domain.Digest([]byte("worktree/" + commandID))[:24],
		ProjectID: project.ID, Title: p.Title, Runtime: p.Runtime, Model: model,
		PermissionMode: mode, Effort: effort, ModelEfforts: modelEfforts, ServiceTier: tier,
		Orchestrator: orchCfg, WorkspaceMode: threadWS}
	ioCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := workspace.Prepare(ioCtx, a.dataDir, project, &t); err != nil {
		return nil, err
	}
	return commit(func(c *store.Command) (any, error) { return c.CreateThread(t) })
}

func (a *App) saveFile(p SaveParams, commit commitCommand) (any, error) {
	t, isThread, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return nil, err
	}
	if isThread {
		locked, err := a.db.IsLeased(t.ID)
		if err != nil {
			return nil, err
		}
		if locked {
			return nil, fmt.Errorf("%w: the session is in use by a run", domain.ErrConflict)
		}
	}
	file, err := workspace.SaveFile(t.Worktree, p.Path, p.Digest, p.Text)
	if err != nil {
		return nil, err
	}
	if !isThread {
		return file, nil
	}
	return commit(func(c *store.Command) (any, error) {
		_, err := c.FileSaved(t.ID)
		return file, err
	})
}
