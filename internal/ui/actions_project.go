package ui

import (
	"fmt"
	"os/exec"
	"runtime"
	"slices"
	"sort"
	"strings"

	"kephal/internal/app"
	"kephal/internal/domain"
)

func (s *desktop) pickProject() {
	s.openProjectPicker()
}

func (s *desktop) projectThreadCount(projectID string) int {
	n := 0
	for _, th := range s.snapshot.Threads {
		if th.ProjectID == projectID {
			n++
		}
	}
	return n
}

func (s *desktop) projectHasActiveRun(projectID string) bool {
	for _, th := range s.snapshot.Threads {
		if th.ProjectID != projectID {
			continue
		}
		switch s.threadState(th.ID) {
		case domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
			return true
		}
	}
	return false
}

func (s *desktop) upsertProjectLocally(proj domain.Project) {
	if proj.ID == "" {
		return
	}
	replaced := false
	for i := range s.snapshot.Projects {
		if s.snapshot.Projects[i].ID == proj.ID {
			s.snapshot.Projects[i] = proj
			replaced = true
			break
		}
	}
	if !replaced {
		s.snapshot.Projects = append(s.snapshot.Projects, proj)
	}
	rx := s.rxInit()
	rx.projects.Set(s.snapshot.Projects)
	bumpU64(rx.snapshotRev)
	s.bumpSettings()
}

func (s *desktop) confirmRemoveProject(proj domain.Project) {
	if proj.ID == "" {
		return
	}
	if s.projectHasActiveRun(proj.ID) {
		msg := fmt.Sprintf(s.tr("Project %q still has an active running session. Stop it before removing."), proj.Name)
		s.pushWarningToast(msg)
		return
	}
	count := s.projectThreadCount(proj.ID)
	var msg string
	if count > 0 {
		msg = fmt.Sprintf(s.tr("Remove project %q from Kephal? This clears %d in-app session(s) only. Local files will NOT be touched."), proj.Name, count)
	} else {
		msg = fmt.Sprintf(s.tr("Remove project %q from Kephal? Local files will NOT be touched."), proj.Name)
	}
	s.askWithPath(s.tr("Remove project"), msg, proj.Path, s.tr("Remove from Kephal"), func() {
		s.removeProject(proj)
	})
}

func (s *desktop) removeProject(proj domain.Project) {
	if proj.ID == "" {
		return
	}
	if s.writes == nil {
		s.applyProjectRemovedLocally(proj.ID)
		if s.isZH() {
			s.pushSaveToast(fmt.Sprintf("已移除项目「%s」", proj.Name))
		} else {
			s.pushSaveToast(fmt.Sprintf("Removed project %q", proj.Name))
		}
		return
	}
	s.call("project.remove", app.ProjectRemoveParams{ProjectID: proj.ID}, nil, func(err error) {
		if err == nil {
			s.applyProjectRemovedLocally(proj.ID)
			if s.isZH() {
				s.pushSaveToast(fmt.Sprintf("已移除项目「%s」", proj.Name))
			} else {
				s.pushSaveToast(fmt.Sprintf("Removed project %q", proj.Name))
			}
		}
	})
}

func (s *desktop) applyProjectRemovedLocally(projectID string) {
	removedThreads := make(map[string]bool)
	keptThreads := make([]domain.Thread, 0, len(s.snapshot.Threads))
	for _, th := range s.snapshot.Threads {
		if th.ProjectID == projectID {
			removedThreads[th.ID] = true
			if pv := s.panels[th.ID]; pv != nil {
				pv.gh.stopWatch()
			}
			delete(s.sessions, th.ID)
			delete(s.panels, th.ID)
			if s.prefs.Settled != nil {
				delete(s.prefs.Settled, th.ID)
			}
			continue
		}
		keptThreads = append(keptThreads, th)
	}
	s.snapshot.Threads = keptThreads

	keptProjects := make([]domain.Project, 0, len(s.snapshot.Projects))
	for _, pr := range s.snapshot.Projects {
		if pr.ID != projectID {
			keptProjects = append(keptProjects, pr)
		}
	}
	s.snapshot.Projects = keptProjects

	if len(removedThreads) > 0 {
		keptRuns := make([]domain.Run, 0, len(s.snapshot.Runs))
		for _, r := range s.snapshot.Runs {
			if !removedThreads[r.ThreadID] {
				keptRuns = append(keptRuns, r)
			}
		}
		s.snapshot.Runs = keptRuns
		s.runsChanged()

		keptApprovals := make([]domain.Approval, 0, len(s.snapshot.Approvals))
		for _, a := range s.snapshot.Approvals {
			if !removedThreads[a.ThreadID] {
				keptApprovals = append(keptApprovals, a)
			}
		}
		s.snapshot.Approvals = keptApprovals

		keptTasks := make([]domain.Task, 0, len(s.snapshot.Tasks))
		for _, tk := range s.snapshot.Tasks {
			if !removedThreads[tk.SourceThreadID] && !removedThreads[tk.TargetThreadID] && !removedThreads[tk.WorkerThreadID] {
				keptTasks = append(keptTasks, tk)
			}
		}
		s.snapshot.Tasks = keptTasks

		keptNav := make([]string, 0, len(s.navHistory))
		for _, tid := range s.navHistory {
			if !removedThreads[tid] {
				keptNav = append(keptNav, tid)
			}
		}
		s.navHistory = keptNav
		if s.navPos >= len(s.navHistory) {
			s.navPos = len(s.navHistory) - 1
		}
	}

	if s.filterProject == projectID {
		s.setFilterProject("")
	}
	if len(s.filterProjects) > 0 {
		s.filterProjects = slices.DeleteFunc(slices.Clone(s.filterProjects), func(id string) bool {
			return id == projectID
		})
		if len(s.filterProjects) == 1 {
			s.setFilterProject(s.filterProjects[0])
		}
		s.bumpPrefs()
	}
	rx := s.rxInit()
	rx.projects.Set(s.snapshot.Projects)
	rx.threads.Set(s.snapshot.Threads)
	rx.runs.Set(s.snapshot.Runs)
	rx.runsRev.Set(s.runsRevision)
	rx.approvals.Set(s.snapshot.Approvals)
	rx.tasks.Set(s.snapshot.Tasks)
	bumpU64(rx.snapshotRev)
	if len(removedThreads) > 0 {
		s.bumpArchived()
	}
	if s.settingsProjectID == projectID {
		s.settingsProjectID = ""
		s.settingsProjectNameID = ""
		if all := s.sortedAllProjects(); len(all) > 0 {
			s.settingsProjectID = all[0].ID
		}
		rx.settingsProjectID.Set(s.settingsProjectID)
		s.bumpSettings()
	}
	if s.project == projectID {
		if vis := s.sortedVisibleProjects(); len(vis) > 0 {
			s.setProject(vis[0].ID)
		} else if len(s.snapshot.Projects) > 0 {
			s.setProject(s.snapshot.Projects[0].ID)
		} else {
			s.setProject("")
		}
	}
	if removedThreads[s.selected] {
		s.closeSessionSidePanels()
		s.setSelected("")
		s.prefs.Thread = ""
		s.target.Store("")
		if len(s.snapshot.Threads) > 0 {
			s.selectThreadWithHistory(s.snapshot.Threads[0], false)
		} else {
			s.setComposingNew(false)
		}
	} else if len(s.snapshot.Projects) == 0 {
		s.setComposingNew(false)
	}
	if s.writes != nil {
		s.wake()
	}
}

// openProjectSettings jumps straight into Settings -> Projects focused on projectID.
func (s *desktop) openProjectSettings(projectID string) {
	rx := s.rxInit()
	s.setFilterMenuOpen(false)
	s.setNewProjectMenuOpen(false)
	s.setNewWorkspaceMenuOpen(false)
	s.settingsProjectPopOpen = false
	rx.settingsProjectPopOpen.Set(false)
	s.settingsProjectIconPopOpen = false
	rx.settingsProjectIconPopOpen.Set(false)
	s.settingsProjectModelPopOpen = false
	rx.settingsProjectModelPopOpen.Set(false)
	s.settingsProjectEffortPopOpen = false
	rx.settingsProjectEffortPopOpen.Set(false)
	s.settingsProjectWorkspaceMenu = false
	rx.settingsProjectWorkspaceMenu.Set(false)
	if projectID != "" {
		s.settingsProjectID = projectID
	} else if s.settingsProjectID == "" {
		if all := s.sortedAllProjects(); len(all) > 0 {
			s.settingsProjectID = all[0].ID
		}
	}
	rx.settingsProjectID.Set(s.settingsProjectID)
	s.settingsProjectNameID = ""
	s.openSettings(5, "")
}

// sortedVisibleProjects returns non-archived projects sorted pinned-first, then alphabetically.
func (s *desktop) sortedVisibleProjects() []domain.Project {
	out := make([]domain.Project, 0, len(s.snapshot.Projects))
	for _, pr := range s.snapshot.Projects {
		if !pr.Archived {
			out = append(out, pr)
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Pinned != out[j].Pinned {
			return out[i].Pinned
		}
		ni, nj := strings.ToLower(out[i].Name), strings.ToLower(out[j].Name)
		if ni != nj {
			return ni < nj
		}
		return out[i].Path < out[j].Path
	})
	return out
}

// sortedAllProjects returns active projects (pinned first, alphabetical) followed by archived projects.
func (s *desktop) sortedAllProjects() []domain.Project {
	active := s.sortedVisibleProjects()
	archived := make([]domain.Project, 0)
	for _, pr := range s.snapshot.Projects {
		if pr.Archived {
			archived = append(archived, pr)
		}
	}
	sort.SliceStable(archived, func(i, j int) bool {
		ni, nj := strings.ToLower(archived[i].Name), strings.ToLower(archived[j].Name)
		if ni != nj {
			return ni < nj
		}
		return archived[i].Path < archived[j].Path
	})
	return append(active, archived...)
}

// activeFilterProjectIDs returns the currently selected sidebar project filter IDs,
// skipping removed or archived projects and staying compatible with single-project s.filterProject.
func (s *desktop) activeFilterProjectIDs() []string {
	var raw []string
	if len(s.filterProjects) > 0 {
		raw = s.filterProjects
	} else if s.filterProject != "" {
		raw = []string{s.filterProject}
	}
	if len(raw) == 0 {
		return nil
	}
	out := make([]string, 0, len(raw))
	seen := make(map[string]bool, len(raw))
	for _, id := range raw {
		if id == "" || seen[id] {
			continue
		}
		pr := s.projectFor(id)
		if pr.ID == "" || pr.Archived {
			continue
		}
		seen[id] = true
		out = append(out, id)
	}
	return out
}

func (s *desktop) isProjectFiltered(projectID string) bool {
	return slices.Contains(s.activeFilterProjectIDs(), projectID)
}

func (s *desktop) setSingleProjectFilter(projectID string) {
	if projectID == "" {
		s.clearProjectFilter()
		return
	}
	s.filterProjects = []string{projectID}
	s.setFilterProject(projectID)
	s.bumpPrefs()
}

func (s *desktop) toggleProjectFilterKey(projectID string) {
	if projectID == "" {
		return
	}
	cur := s.activeFilterProjectIDs()
	if idx := slices.Index(cur, projectID); idx >= 0 {
		cur = slices.Delete(cur, idx, idx+1)
	} else {
		cur = append(cur, projectID)
	}
	s.filterProjects = cur
	if len(cur) == 1 {
		s.setFilterProject(cur[0])
	} else {
		s.setFilterProject("")
	}
	s.bumpPrefs()
}

func (s *desktop) clearProjectFilter() {
	s.filterProjects = nil
	s.setFilterProject("")
	s.bumpPrefs()
}

func (s *desktop) updateProject(params app.ProjectUpdateParams) {
	if strings.TrimSpace(params.ProjectID) == "" {
		return
	}
	inSettings := s.settings
	s.applyProjectUpdatedLocally(params)
	toastMsg := "Project settings saved"
	if s.isZH() {
		toastMsg = "已保存项目设置"
	}
	if s.writes == nil {
		if inSettings {
			s.pushSaveToast(toastMsg)
		}
		return
	}
	var updated domain.Project
	s.call("project.update", params, &updated, func(err error) {
		if err == nil && updated.ID != "" {
			s.upsertProjectLocally(updated)
			if inSettings {
				s.pushSaveToast(toastMsg)
			}
		}
	})
}

func (s *desktop) applyProjectUpdatedLocally(params app.ProjectUpdateParams) {
	for i := range s.snapshot.Projects {
		pr := &s.snapshot.Projects[i]
		if pr.ID != params.ProjectID {
			continue
		}
		if params.Name != nil {
			if name := strings.TrimSpace(*params.Name); name != "" {
				pr.Name = name
			}
		}
		if params.ResetIcon {
			pr.Icon = nil
		} else if params.Icon != nil {
			if params.Icon.IsZero() {
				pr.Icon = nil
			} else {
				ic := *params.Icon
				pr.Icon = &ic
			}
		}
		if params.Pinned != nil {
			pr.Pinned = *params.Pinned
		}
		if params.Archived != nil {
			pr.Archived = *params.Archived
			if pr.Archived {
				// Archived projects are removed from active sidebar filters.
				if s.filterProject == pr.ID {
					s.setFilterProject("")
				}
				if len(s.filterProjects) > 0 {
					s.filterProjects = slices.DeleteFunc(slices.Clone(s.filterProjects), func(id string) bool {
						return id == pr.ID
					})
					if len(s.filterProjects) == 1 {
						s.setFilterProject(s.filterProjects[0])
					}
					s.bumpPrefs()
				}
			}
		}
		if params.ResetModelDefaults {
			pr.DefaultRuntime = ""
			pr.DefaultModel = ""
			pr.DefaultEffort = domain.EffortDefault
			pr.DefaultServiceTier = domain.TierDefault
		} else {
			if params.DefaultRuntime != nil {
				pr.DefaultRuntime = strings.ToLower(strings.TrimSpace(*params.DefaultRuntime))
			}
			if params.DefaultModel != nil {
				pr.DefaultModel = strings.TrimSpace(*params.DefaultModel)
			}
			if params.DefaultEffort != nil {
				pr.DefaultEffort = domain.NormalizeEffortLevel(*params.DefaultEffort)
			}
			if params.DefaultServiceTier != nil {
				pr.DefaultServiceTier = domain.NormalizeServiceTier(*params.DefaultServiceTier)
			}
		}
		if params.WorkspaceMode != nil {
			pr.WorkspaceMode = domain.NormalizeWorkspaceMode(*params.WorkspaceMode)
		}
		rx := s.rxInit()
		rx.projects.Set(s.snapshot.Projects)
		bumpU64(rx.snapshotRev)
		s.bumpSettings()
		break
	}
}

func (s *desktop) isFavoriteModel(rt, modelID string) bool {
	if s.prefs.FavoriteModels == nil {
		return false
	}
	return s.prefs.FavoriteModels[strings.ToLower(strings.TrimSpace(rt))+":"+strings.ToLower(strings.TrimSpace(modelID))]
}

func (s *desktop) toggleFavoriteModel(rt, modelID string) {
	key := strings.ToLower(strings.TrimSpace(rt)) + ":" + strings.ToLower(strings.TrimSpace(modelID))
	if key == ":" {
		return
	}
	if s.prefs.FavoriteModels == nil {
		s.prefs.FavoriteModels = make(map[string]bool)
	}
	if s.prefs.FavoriteModels[key] {
		delete(s.prefs.FavoriteModels, key)
	} else {
		s.prefs.FavoriteModels[key] = true
	}
	s.bumpPrefs()
	s.persistLayout()
}

func (s *desktop) openFolderInOS(dirPath string) {
	p := strings.TrimSpace(dirPath)
	if p == "" {
		return
	}
	go func() {
		var cmd *exec.Cmd
		switch runtime.GOOS {
		case "darwin":
			cmd = exec.Command("open", p)
		case "windows":
			cmd = exec.Command("explorer", p)
		default:
			cmd = exec.Command("xdg-open", p)
		}
		_ = cmd.Run()
	}()
}
