package ui

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"
)

type ghPanelState struct {
	repoSlug    string
	viewerLogin string
	repoEdit    bool
	repoDraft   string
	branch      string
	ghAvailable bool
	ghAuthed    bool
	ghAuthErr   string

	// PR list & detail
	prFilter          string // open | merged | closed | all
	prSearch          string
	prLoaded          bool
	prLoading         bool
	prList            []app.GitHubPRSummary
	prSelected        int
	prDetail          *app.GitHubPRDetail
	prDetailLoading   bool
	prSubTab          int // 0=Overview&Discussion, 1=Checks&Fix, 2=Files
	prCommentDraft    string
	prCommentPreview  bool
	prCommentSending  bool
	prReviewMode      string // COMMENT | APPROVE | REQUEST_CHANGES
	prReplyThreadID   string
	prReplyDraft      string
	prReplySending    bool
	prMergeMethod     string // squash | merge | rebase
	prDeleteBranch    bool
	prMerging         bool
	prActionBusy      bool
	prCreating        bool
	prCreateTitle     string
	prCreateBase      string
	prCreateBody      string
	prCreateDraft     bool
	prCreateSending   bool
	prWatchEnabled    bool
	prWatchAutoFix    bool
	prWatchPR         int
	prWatchLastAt     time.Time
	prWatchLastSig    string
	prWatchCancel     context.CancelFunc
	prCheckLogs       map[string]string
	prCheckLogOpen         map[string]bool
	prCheckLogLoading      map[string]bool
	prFixingCI             bool
	prAutoFixDispatchedSig string
	prMoreMenuOpen         bool
	prMergeMenuOpen   bool

	// Issue list & detail
	issueFilter         string // open | closed | all
	issueSearch         string
	issueLoaded         bool
	issueLoading        bool
	issueList           []app.GitHubIssueSummary
	issueSelected       int
	issueDetail         *app.GitHubIssueDetail
	issueDetailLoading  bool
	issueCommentDraft   string
	issueCommentPreview bool
	issueCommentSending bool
	issueActionBusy     bool
	issueMoreMenuOpen   bool
}

func workspaceGitHubTarget(id string) (threadID, projectID string) {
	if strings.HasPrefix(id, "cli-proj:") {
		return "", strings.TrimPrefix(id, "cli-proj:")
	}
	return id, ""
}

func (g *ghPanelState) ensureDefaults() {
	if g.prFilter == "" {
		g.prFilter = "open"
	}
	if g.prReviewMode == "" {
		g.prReviewMode = "COMMENT"
	}
	if g.prMergeMethod == "" {
		g.prMergeMethod = "squash"
	}
	if g.issueFilter == "" {
		g.issueFilter = "open"
	}
	if g.prCheckLogs == nil {
		g.prCheckLogs = map[string]string{}
	}
	if g.prCheckLogOpen == nil {
		g.prCheckLogOpen = map[string]bool{}
	}
	if g.prCheckLogLoading == nil {
		g.prCheckLogLoading = map[string]bool{}
	}
}

func (g *ghPanelState) stopWatch() {
	if g.prWatchCancel != nil {
		g.prWatchCancel()
		g.prWatchCancel = nil
	}
	g.prWatchEnabled = false
	g.prWatchPR = 0
	g.prAutoFixDispatchedSig = ""
}

func prChecksSignature(checks []app.GitHubCheck) string {
	if len(checks) == 0 {
		return ""
	}
	parts := make([]string, 0, len(checks))
	for _, ch := range checks {
		parts = append(parts, ch.Name+"="+strings.ToUpper(ch.Status)+"/"+strings.ToUpper(ch.Conclusion))
	}
	sort.Strings(parts)
	return strings.Join(parts, ";")
}

func prCheckIsFail(ch app.GitHubCheck) bool {
	st := strings.ToUpper(strings.TrimSpace(ch.Status))
	conc := strings.ToUpper(strings.TrimSpace(ch.Conclusion))
	if st == "FAILURE" || st == "ERROR" {
		return true
	}
	switch conc {
	case "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE", "ERROR":
		return true
	default:
		return false
	}
}

func prCheckIsPass(ch app.GitHubCheck) bool {
	st := strings.ToUpper(strings.TrimSpace(ch.Status))
	conc := strings.ToUpper(strings.TrimSpace(ch.Conclusion))
	if st == "SUCCESS" {
		return true
	}
	return st == "COMPLETED" && (conc == "SUCCESS" || conc == "NEUTRAL" || conc == "SKIPPED")
}

func countUnresolvedReviewThreads(detail *app.GitHubPRDetail) int {
	if detail == nil {
		return 0
	}
	n := 0
	for _, th := range detail.ReviewThreads {
		if !th.IsResolved && len(th.Comments) > 0 {
			n++
		}
	}
	return n
}

// buildPRCheckFixPrompt builds an actionable repair prompt for the Agent with failed CI logs & context.
func buildPRCheckFixPrompt(detail app.GitHubPRDetail, targetCheck string, logs map[string]string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "请监测并修复 PR #%d (%s) 的 CI 检查失败。\n\n", detail.Number, detail.Title)
	if detail.RepoSlug != "" {
		fmt.Fprintf(&b, "- 仓库: `%s`\n", detail.RepoSlug)
	}
	if detail.HeadRef != "" && detail.BaseRef != "" {
		fmt.Fprintf(&b, "- 分支: `%s` → `%s`\n", detail.HeadRef, detail.BaseRef)
	}
	if detail.URL != "" {
		fmt.Fprintf(&b, "- 链接: %s\n", detail.URL)
	}
	b.WriteString("\n### 失败的检查项\n")
	added := 0
	for _, ch := range detail.Checks {
		if targetCheck != "" && ch.Name != targetCheck {
			continue
		}
		if targetCheck == "" && !prCheckIsFail(ch) {
			continue
		}
		added++
		fmt.Fprintf(&b, "\n#### %d. %s", added, ch.Name)
		if ch.Workflow != "" {
			fmt.Fprintf(&b, " (%s)", ch.Workflow)
		}
		fmt.Fprintf(&b, " — `%s / %s`\n", ch.Status, ch.Conclusion)
		if ch.DetailsURL != "" {
			fmt.Fprintf(&b, "- 检查链接: %s\n", ch.DetailsURL)
		}
		if strings.TrimSpace(ch.Summary) != "" {
			fmt.Fprintf(&b, "- 摘要:\n```\n%s\n```\n", strings.TrimSpace(ch.Summary))
		}
		if rawLog := strings.TrimSpace(logs[ch.Name]); rawLog != "" {
			fmt.Fprintf(&b, "- 失败日志片段:\n```\n%s\n```\n", rawLog)
		}
	}
	if added == 0 {
		b.WriteString("- 请先运行项目的本地构建与测试命令定位并修复当前 PR 分支上的检查失败。\n")
	}
	b.WriteString("\n### 修复要求\n")
	b.WriteString("1. 根据失败日志定位根因并修改对应代码或测试。\n")
	b.WriteString("2. 在本地重新运行相关构建、lint 与测试确保全部通过。\n")
	b.WriteString("3. 总结根因、改动文件及验证结果（如需推送更新到 PR 分支请告知或直接提交）。\n")
	return b.String()
}

// buildPRReviewFixPrompt packages unresolved inline review threads and review comments for Agent repair.
func buildPRReviewFixPrompt(detail app.GitHubPRDetail) string {
	var b strings.Builder
	fmt.Fprintf(&b, "请处理并修复 PR #%d (%s) 中的代码评审意见。\n\n", detail.Number, detail.Title)
	if detail.RepoSlug != "" {
		fmt.Fprintf(&b, "- 仓库: `%s`\n", detail.RepoSlug)
	}
	if detail.HeadRef != "" && detail.BaseRef != "" {
		fmt.Fprintf(&b, "- 分支: `%s` → `%s`\n", detail.HeadRef, detail.BaseRef)
	}

	idx := 0
	for _, th := range detail.ReviewThreads {
		if th.IsResolved || len(th.Comments) == 0 {
			continue
		}
		idx++
		lineNo := th.Line
		if lineNo == 0 {
			lineNo = th.OriginalLine
		}
		if lineNo > 0 {
			fmt.Fprintf(&b, "\n### 评审点 %d: `%s:%d`\n", idx, th.Path, lineNo)
		} else {
			fmt.Fprintf(&b, "\n### 评审点 %d: `%s`\n", idx, th.Path)
		}
		if strings.TrimSpace(th.DiffHunk) != "" {
			fmt.Fprintf(&b, "```diff\n%s\n```\n", strings.TrimSpace(th.DiffHunk))
		}
		for _, cm := range th.Comments {
			fmt.Fprintf(&b, "- **@%s**: %s\n", cm.Author, strings.TrimSpace(cm.Body))
		}
	}

	for _, rv := range detail.Reviews {
		if rv.State == "CHANGES_REQUESTED" && strings.TrimSpace(rv.Body) != "" {
			idx++
			fmt.Fprintf(&b, "\n### 评审总结 %d (@%s · %s)\n%s\n", idx, rv.Author, rv.State, strings.TrimSpace(rv.Body))
		}
	}

	if idx == 0 && len(detail.Comments) > 0 {
		b.WriteString("\n### 最近讨论评论\n")
		start := max(0, len(detail.Comments)-5)
		for _, cm := range detail.Comments[start:] {
			fmt.Fprintf(&b, "- **@%s**: %s\n", cm.Author, strings.TrimSpace(cm.Body))
		}
	}

	b.WriteString("\n### 处理要求\n")
	b.WriteString("1. 逐条核对评审意见并在代码中完成修改（如有不同技术看法请说明原因）。\n")
	b.WriteString("2. 运行相关测试确保无回归。\n")
	b.WriteString("3. 按评审点列出修改说明，方便直接回复 PR 评审线程。\n")
	return b.String()
}

// buildPRConflictFixPrompt instructs the Agent to resolve merge conflicts cleanly.
func buildPRConflictFixPrompt(detail app.GitHubPRDetail) string {
	var b strings.Builder
	fmt.Fprintf(&b, "PR #%d (%s) 存在合并冲突，请帮我解决冲突。\n\n", detail.Number, detail.Title)
	if detail.HeadRef != "" && detail.BaseRef != "" {
		fmt.Fprintf(&b, "- 当前分支: `%s`\n- 目标分支: `%s`\n", detail.HeadRef, detail.BaseRef)
	}
	b.WriteString("\n### 操作步骤\n")
	b.WriteString("1. 拉取最新目标分支并合并/变基到当前分支。\n")
	b.WriteString("2. 逐个检查冲突文件，保留双方正确逻辑并消除冲突标记。\n")
	b.WriteString("3. 运行构建与测试验证合并结果无误，并汇报修改摘要。\n")
	return b.String()
}

// buildIssueWorkPrompt packages a GitHub Issue and its discussion into an actionable Agent prompt.
func buildIssueWorkPrompt(detail app.GitHubIssueDetail) string {
	var b strings.Builder
	fmt.Fprintf(&b, "请处理 GitHub Issue #%d: %s\n\n", detail.Number, detail.Title)
	if detail.RepoSlug != "" {
		fmt.Fprintf(&b, "- 仓库: `%s`\n", detail.RepoSlug)
	}
	if detail.URL != "" {
		fmt.Fprintf(&b, "- 链接: %s\n", detail.URL)
	}
	if len(detail.Labels) > 0 {
		fmt.Fprintf(&b, "- 标签: %s\n", strings.Join(detail.Labels, ", "))
	}
	b.WriteString("\n### Issue 描述\n")
	if strings.TrimSpace(detail.Body) != "" {
		b.WriteString(strings.TrimSpace(detail.Body) + "\n")
	} else {
		b.WriteString("（无额外正文描述）\n")
	}
	if len(detail.Comments) > 0 {
		b.WriteString("\n### 讨论记录\n")
		start := max(0, len(detail.Comments)-8)
		for _, cm := range detail.Comments[start:] {
			fmt.Fprintf(&b, "- **@%s**: %s\n", cm.Author, strings.TrimSpace(cm.Body))
		}
	}
	b.WriteString("\n### 期望结果\n")
	b.WriteString("1. 分析问题原因或需求边界，定位涉及的代码文件。\n")
	b.WriteString("2. 实现修复或功能，并补充/运行相关测试进行验证。\n")
	b.WriteString("3. 输出清晰的变更总结，便于关联 PR 或回复 Issue。\n")
	return b.String()
}

// --- Async RPC Actions ---

func (s *desktop) loadGitHubPRs(id string, force bool) {
	pv := s.panel(id)
	pv.gh.ensureDefaults()
	if pv.gh.prLoading && !force {
		return
	}
	pv.gh.prLoading = true
	pv.bumpGH()
	if s.ctx == nil {
		pv.gh.prLoading = false
		pv.bumpGH()
		return
	}
	tid, pid := workspaceGitHubTarget(id)
	req := app.GitHubListParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		State:     pv.gh.prFilter,
		Limit:     30,
	}
	go func() {
		var res app.GitHubPRListResult
		err := s.client.Call(s.ctx, "github.pr.list", "", req, &res)
		s.post(func() {
			defer pv.bumpGH()
			pv.gh.prLoading = false
			pv.gh.prLoaded = true
			if res.RepoSlug != "" {
				pv.gh.repoSlug = res.RepoSlug
			}
			if res.CurrentBranch != "" {
				pv.gh.branch = res.CurrentBranch
			}
			pv.gh.ghAvailable = res.GHAvailable
			pv.gh.ghAuthed = res.GHAuthenticated
			pv.gh.ghAuthErr = res.AuthError
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.gh.prList = res.PRs
		})
	}()
}

func (s *desktop) loadGitHubPRDetail(id string, number int, silent bool) {
	if number <= 0 {
		return
	}
	pv := s.panel(id)
	pv.gh.ensureDefaults()
	pv.gh.prSelected = number
	if !silent {
		pv.gh.prDetailLoading = true
	}
	pv.bumpGH()
	if s.ctx == nil {
		pv.gh.prDetailLoading = false
		pv.bumpGH()
		return
	}
	tid, pid := workspaceGitHubTarget(id)
	req := app.GitHubDetailParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
	}
	go func() {
		var res app.GitHubPRDetail
		err := s.client.Call(s.ctx, "github.pr.detail", "", req, &res)
		s.post(func() {
			defer pv.bumpGH()
			pv.gh.prDetailLoading = false
			if err != nil {
				if !silent {
					s.pushErrorToast(err.Error())
				}
				return
			}
			if pv.gh.prSelected != number {
				return
			}
			if res.RepoSlug != "" {
				pv.gh.repoSlug = res.RepoSlug
			}
			prevSig := pv.gh.prWatchLastSig
			newSig := prChecksSignature(res.Checks)
			pv.gh.prDetail = &res
			pv.gh.prWatchLastAt = time.Now()

			// Sync summary back into list row so badges stay fresh.
			for i := range pv.gh.prList {
				if pv.gh.prList[i].Number == res.Number {
					pv.gh.prList[i] = res.GitHubPRSummary
					break
				}
			}

			// Watch mode transition detection.
			if pv.gh.prWatchEnabled && pv.gh.prWatchPR == number {
				if prevSig != "" && prevSig != newSig {
					if res.CheckFailCount > 0 {
						s.pushWarningToast(fmt.Sprintf("PR #%d 检测到 %d 项 CI 检查失败", res.Number, res.CheckFailCount))
						if pv.gh.prWatchAutoFix && !pv.gh.prFixingCI && pv.gh.prAutoFixDispatchedSig != newSig && !s.hasActiveRunForWorkspaceTarget(id) {
							pv.gh.prAutoFixDispatchedSig = newSig
							t := domain.Thread{ID: id}
							s.triggerPRCheckFix(t, pv, res, "")
						}
					} else if res.CheckPendingCount == 0 && res.CheckPassCount > 0 {
						pv.gh.prAutoFixDispatchedSig = ""
						s.pushSaveToast(fmt.Sprintf("PR #%d 全部 %d 项 CI 检查已通过，可准备合并", res.Number, res.CheckPassCount))
					}
				}
				pv.gh.prWatchLastSig = newSig
			}
		})
	}()
}

func (s *desktop) togglePRWatch(id string, pv *panelView, number int) {
	pv.gh.ensureDefaults()
	if pv.gh.prWatchEnabled && pv.gh.prWatchPR == number {
		pv.gh.stopWatch()
		pv.bumpGH()
		s.pushInfoToast(fmt.Sprintf("已停止监测 PR #%d CI 状态", number))
		return
	}
	pv.gh.stopWatch()
	pv.gh.prWatchEnabled = true
	pv.gh.prWatchPR = number
	if pv.gh.prDetail != nil && pv.gh.prDetail.Number == number {
		pv.gh.prWatchLastSig = prChecksSignature(pv.gh.prDetail.Checks)
	}
	pv.gh.prWatchLastAt = time.Now()
	pv.bumpGH()
	s.pushInfoToast(fmt.Sprintf("已开启 PR #%d CI 持续监测（每 20 秒同步）", number))
	if s.ctx == nil {
		return
	}
	wCtx, cancel := context.WithCancel(s.ctx)
	pv.gh.prWatchCancel = cancel
	go func() {
		ticker := time.NewTicker(20 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-wCtx.Done():
				return
			case <-ticker.C:
				s.post(func() {
					if s.panels[id] != pv {
						pv.gh.stopWatch()
						return
					}
					if !pv.gh.prWatchEnabled || pv.gh.prWatchPR != number {
						return
					}
					s.loadGitHubPRDetail(id, number, true)
				})
			}
		}
	}()
}

func (s *desktop) loadPRCheckLog(id string, pv *panelView, ch app.GitHubCheck) {
	pv.gh.ensureDefaults()
	if pv.gh.prCheckLogLoading[ch.Name] {
		return
	}
	pv.gh.prCheckLogOpen[ch.Name] = true
	pv.bumpGH()
	if _, ok := pv.gh.prCheckLogs[ch.Name]; ok {
		return
	}
	if s.ctx == nil {
		return
	}
	pv.gh.prCheckLogLoading[ch.Name] = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	req := app.GitHubCheckLogParams{
		ThreadID:   tid,
		ProjectID:  pid,
		Repo:       pv.gh.repoSlug,
		RunID:      ch.RunID,
		DetailsURL: ch.DetailsURL,
		CheckName:  ch.Name,
	}
	go func() {
		var res app.GitHubCheckLogResult
		err := s.client.Call(s.ctx, "github.pr.check_log", "", req, &res)
		s.post(func() {
			defer pv.bumpGH()
			pv.gh.prCheckLogLoading[ch.Name] = false
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.gh.prCheckLogs[ch.Name] = res.Log
		})
	}()
}

func (s *desktop) triggerPRCheckFix(t domain.Thread, pv *panelView, detail app.GitHubPRDetail, targetCheck string) {
	pv.gh.ensureDefaults()
	if pv.gh.prFixingCI {
		return
	}
	// Collect failing checks whose logs haven't been fetched yet (max 3).
	var toFetch []app.GitHubCheck
	for _, ch := range detail.Checks {
		if targetCheck != "" && ch.Name != targetCheck {
			continue
		}
		if targetCheck == "" && !prCheckIsFail(ch) {
			continue
		}
		if _, cached := pv.gh.prCheckLogs[ch.Name]; !cached && (ch.RunID != "" || ch.DetailsURL != "") {
			toFetch = append(toFetch, ch)
			if len(toFetch) >= 3 {
				break
			}
		}
	}

	pv.gh.prFixingCI = true
	pv.bumpGH()
	dispatch := func() {
		prompt := buildPRCheckFixPrompt(detail, targetCheck, pv.gh.prCheckLogs)
		toast := fmt.Sprintf("已将 PR #%d CI 修复任务派发给当前会话 Agent", detail.Number)
		if targetCheck != "" {
			toast = fmt.Sprintf("已将检查 %q 修复任务派发给 Agent", targetCheck)
		}
		s.dispatchPromptToSessionWithDone(t.ID, prompt, toast, func(ok bool) {
			pv.gh.prFixingCI = false
			if !ok {
				pv.gh.prAutoFixDispatchedSig = ""
			}
			pv.bumpGH()
		})
	}

	if len(toFetch) == 0 || s.ctx == nil {
		dispatch()
		return
	}

	tid, pid := workspaceGitHubTarget(t.ID)
	repoSlug := pv.gh.repoSlug
	go func() {
		var wg sync.WaitGroup
		var mu sync.Mutex
		fetched := make(map[string]string, len(toFetch))
		for _, ch := range toFetch {
			item := ch
			wg.Add(1)
			go func() {
				defer wg.Done()
				var res app.GitHubCheckLogResult
				if err := s.client.Call(s.ctx, "github.pr.check_log", "", app.GitHubCheckLogParams{
					ThreadID:   tid,
					ProjectID:  pid,
					Repo:       repoSlug,
					RunID:      item.RunID,
					DetailsURL: item.DetailsURL,
					CheckName:  item.Name,
				}, &res); err == nil && res.Log != "" {
					mu.Lock()
					fetched[item.Name] = res.Log
					mu.Unlock()
				}
			}()
		}
		wg.Wait()
		s.post(func() {
			for k, v := range fetched {
				pv.gh.prCheckLogs[k] = v
			}
			dispatch()
		})
	}()
}

func (s *desktop) submitPRCommentOrReview(id string, pv *panelView, number int) {
	pv.gh.ensureDefaults()
	body := strings.TrimSpace(pv.gh.prCommentDraft)
	mode := pv.gh.prReviewMode
	if mode != "APPROVE" && body == "" {
		s.pushWarningToast("请输入评论或评审内容")
		return
	}
	if pv.gh.prCommentSending {
		return
	}
	if s.ctx == nil {
		// Headless/demo mode local append
		if pv.gh.prDetail != nil && pv.gh.prDetail.Number == number {
			if mode == "COMMENT" {
				pv.gh.prDetail.Comments = append(pv.gh.prDetail.Comments, app.GitHubComment{
					ID:        "local-" + domain.ID()[:8],
					Author:    "you",
					Body:      body,
					CreatedAt: time.Now(),
				})
			} else {
				pv.gh.prDetail.Reviews = append(pv.gh.prDetail.Reviews, app.GitHubReview{
					ID:          "local-rv-" + domain.ID()[:8],
					Author:      "you",
					State:       mode,
					Body:        body,
					SubmittedAt: time.Now(),
				})
			}
		}
		pv.gh.prCommentDraft = ""
		pv.bumpGH()
		s.pushSaveToast(fmt.Sprintf("已提交 PR #%d 回复", number))
		return
	}
	pv.gh.prCommentSending = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	method := "github.pr.comment"
	var payload any = app.GitHubCommentParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
		Body:      body,
	}
	if mode == "APPROVE" || mode == "REQUEST_CHANGES" {
		method = "github.pr.review"
		payload = app.GitHubReviewParams{
			ThreadID:  tid,
			ProjectID: pid,
			Repo:      pv.gh.repoSlug,
			Number:    number,
			Event:     mode,
			Body:      body,
		}
	}
	var res app.GitHubActionResult
	s.call(method, payload, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.prCommentSending = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		pv.gh.prCommentDraft = ""
		pv.gh.prCommentPreview = false
		if res.Message != "" {
			s.pushSaveToast(res.Message)
		}
		s.loadGitHubPRDetail(id, number, true)
	})
}

func (s *desktop) submitPRThreadReply(id string, pv *panelView, number int, threadGraphID string) {
	body := strings.TrimSpace(pv.gh.prReplyDraft)
	if body == "" || pv.gh.prReplySending {
		return
	}
	if s.ctx == nil {
		if pv.gh.prDetail != nil {
			for i := range pv.gh.prDetail.ReviewThreads {
				if pv.gh.prDetail.ReviewThreads[i].ID == threadGraphID {
					pv.gh.prDetail.ReviewThreads[i].Comments = append(pv.gh.prDetail.ReviewThreads[i].Comments, app.GitHubComment{
						ID:        "local-r-" + domain.ID()[:8],
						Author:    "you",
						Body:      body,
						CreatedAt: time.Now(),
					})
					break
				}
			}
		}
		pv.gh.prReplyDraft = ""
		pv.gh.prReplyThreadID = ""
		pv.bumpGH()
		s.pushSaveToast("已发送评审回复")
		return
	}
	pv.gh.prReplySending = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.pr.comment", app.GitHubCommentParams{
		ThreadID:      tid,
		ProjectID:     pid,
		Repo:          pv.gh.repoSlug,
		Number:        number,
		Body:          body,
		ReplyThreadID: threadGraphID,
	}, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.prReplySending = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		pv.gh.prReplyDraft = ""
		pv.gh.prReplyThreadID = ""
		s.pushSaveToast("已发送评审回复")
		s.loadGitHubPRDetail(id, number, true)
	})
}

func (s *desktop) togglePRReviewThreadResolve(id string, pv *panelView, number int, threadGraphID string, resolve bool) {
	if pv.gh.prActionBusy {
		return
	}
	if s.ctx == nil {
		if pv.gh.prDetail != nil {
			for i := range pv.gh.prDetail.ReviewThreads {
				if pv.gh.prDetail.ReviewThreads[i].ID == threadGraphID {
					pv.gh.prDetail.ReviewThreads[i].IsResolved = resolve
					break
				}
			}
		}
		pv.bumpGH()
		return
	}
	pv.gh.prActionBusy = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.pr.resolve_thread", app.GitHubResolveThreadParams{
		ThreadID:       tid,
		ProjectID:      pid,
		Repo:           pv.gh.repoSlug,
		ReviewThreadID: threadGraphID,
		Resolve:        resolve,
	}, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.prActionBusy = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.loadGitHubPRDetail(id, number, true)
	})
}

func (s *desktop) mergeGitHubPR(id string, pv *panelView, number int) {
	pv.gh.ensureDefaults()
	if pv.gh.prMerging {
		return
	}
	if s.ctx == nil {
		if pv.gh.prDetail != nil && pv.gh.prDetail.Number == number {
			pv.gh.prDetail.State = "MERGED"
		}
		pv.bumpGH()
		s.pushSaveToast(fmt.Sprintf("PR #%d 已合并", number))
		return
	}
	pv.gh.prMerging = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.pr.merge", app.GitHubMergeParams{
		ThreadID:     tid,
		ProjectID:    pid,
		Repo:         pv.gh.repoSlug,
		Number:       number,
		Method:       pv.gh.prMergeMethod,
		DeleteBranch: pv.gh.prDeleteBranch,
	}, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.prMerging = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		pv.gh.stopWatch()
		s.pushSaveToast(firstNonEmptyUI(res.Message, fmt.Sprintf("PR #%d 已合并", number)))
		s.loadGitHubPRDetail(id, number, true)
		s.loadGitHubPRs(id, true)
	})
}

func (s *desktop) runGitHubPRAction(id string, pv *panelView, number int, act string) {
	if pv.gh.prActionBusy {
		return
	}
	if s.ctx == nil {
		s.pushSaveToast(fmt.Sprintf("已执行 PR #%d 操作: %s", number, act))
		return
	}
	pv.gh.prActionBusy = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.pr.action", app.GitHubPRActionParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
		Action:    act,
	}, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.prActionBusy = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		if res.Message != "" {
			s.pushSaveToast(res.Message)
		}
		s.loadGitHubPRDetail(id, number, true)
		s.loadGitHubPRs(id, true)
	})
}

func (s *desktop) createGitHubPR(id string, pv *panelView) {
	title := strings.TrimSpace(pv.gh.prCreateTitle)
	if title == "" {
		s.pushWarningToast("请填写 PR 标题")
		return
	}
	if pv.gh.prCreateSending || s.ctx == nil {
		return
	}
	pv.gh.prCreateSending = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubPRCreateResult
	s.call("github.pr.create", app.GitHubPRCreateParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Title:     title,
		Body:      pv.gh.prCreateBody,
		Base:      strings.TrimSpace(pv.gh.prCreateBase),
		Draft:     pv.gh.prCreateDraft,
	}, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.prCreateSending = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		pv.gh.prCreating = false
		pv.gh.prCreateTitle = ""
		pv.gh.prCreateBody = ""
		pv.gh.prCreateBase = ""
		pv.gh.prCreateDraft = false
		s.pushSaveToast(fmt.Sprintf("已创建 PR #%d", res.Number))
		s.loadGitHubPRs(id, true)
		if res.Number > 0 {
			s.loadGitHubPRDetail(id, res.Number, false)
		}
	})
}

func (s *desktop) loadGitHubIssues(id string, force bool) {
	pv := s.panel(id)
	pv.gh.ensureDefaults()
	if pv.gh.issueLoading && !force {
		return
	}
	pv.gh.issueLoading = true
	pv.bumpGH()
	if s.ctx == nil {
		pv.gh.issueLoading = false
		pv.bumpGH()
		return
	}
	tid, pid := workspaceGitHubTarget(id)
	req := app.GitHubListParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		State:     pv.gh.issueFilter,
		Limit:     30,
	}
	go func() {
		var res app.GitHubIssueListResult
		err := s.client.Call(s.ctx, "github.issue.list", "", req, &res)
		s.post(func() {
			defer pv.bumpGH()
			pv.gh.issueLoading = false
			pv.gh.issueLoaded = true
			if res.RepoSlug != "" {
				pv.gh.repoSlug = res.RepoSlug
			}
			if res.ViewerLogin != "" {
				pv.gh.viewerLogin = res.ViewerLogin
			}
			pv.gh.ghAvailable = res.GHAvailable
			pv.gh.ghAuthed = res.GHAuthenticated
			pv.gh.ghAuthErr = res.AuthError
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.gh.issueList = res.Issues
		})
	}()
}

func (s *desktop) loadGitHubIssueDetail(id string, number int, silent bool) {
	if number <= 0 {
		return
	}
	pv := s.panel(id)
	pv.gh.ensureDefaults()
	pv.gh.issueSelected = number
	if !silent {
		pv.gh.issueDetailLoading = true
	}
	pv.bumpGH()
	if s.ctx == nil {
		pv.gh.issueDetailLoading = false
		pv.bumpGH()
		return
	}
	tid, pid := workspaceGitHubTarget(id)
	req := app.GitHubDetailParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
	}
	go func() {
		var res app.GitHubIssueDetail
		err := s.client.Call(s.ctx, "github.issue.detail", "", req, &res)
		s.post(func() {
			defer pv.bumpGH()
			pv.gh.issueDetailLoading = false
			if err != nil {
				if !silent {
					s.pushErrorToast(err.Error())
				}
				return
			}
			if pv.gh.issueSelected != number {
				return
			}
			if res.RepoSlug != "" {
				pv.gh.repoSlug = res.RepoSlug
			}
			if res.ViewerLogin != "" {
				pv.gh.viewerLogin = res.ViewerLogin
			}
			pv.gh.issueDetail = &res
			for i := range pv.gh.issueList {
				if pv.gh.issueList[i].Number == res.Number {
					pv.gh.issueList[i] = res.GitHubIssueSummary
					break
				}
			}
		})
	}()
}

func (s *desktop) submitIssueComment(id string, pv *panelView, number int) {
	body := strings.TrimSpace(pv.gh.issueCommentDraft)
	if body == "" || pv.gh.issueCommentSending {
		return
	}
	if s.ctx == nil {
		if pv.gh.issueDetail != nil && pv.gh.issueDetail.Number == number {
			author := firstNonEmptyUI(pv.gh.viewerLogin, pv.gh.issueDetail.ViewerLogin, "you")
			pv.gh.issueDetail.Comments = append(pv.gh.issueDetail.Comments, app.GitHubComment{
				ID:        "local-ic-" + domain.ID()[:8],
				Author:    author,
				Body:      body,
				CreatedAt: time.Now(),
			})
		}
		pv.gh.issueCommentDraft = ""
		pv.bumpGH()
		s.pushSaveToast(fmt.Sprintf("已在 Issue #%d 发表评论", number))
		return
	}
	pv.gh.issueCommentSending = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.issue.comment", app.GitHubCommentParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
		Body:      body,
	}, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.issueCommentSending = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		pv.gh.issueCommentDraft = ""
		pv.gh.issueCommentPreview = false
		s.pushSaveToast(firstNonEmptyUI(res.Message, fmt.Sprintf("已在 Issue #%d 发表评论", number)))
		s.loadGitHubIssueDetail(id, number, true)
	})
}

func (s *desktop) setGitHubIssueState(id string, pv *panelView, number int, act string) {
	if pv.gh.issueActionBusy {
		return
	}
	if s.ctx == nil {
		if pv.gh.issueDetail != nil && pv.gh.issueDetail.Number == number {
			if act == "close" {
				pv.gh.issueDetail.State = "closed"
			} else {
				pv.gh.issueDetail.State = "open"
			}
		}
		pv.bumpGH()
		return
	}
	pv.gh.issueActionBusy = true
	pv.bumpGH()
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.issue.state", app.GitHubIssueStateParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
		Action:    act,
	}, &res, func(err error) {
		defer pv.bumpGH()
		pv.gh.issueActionBusy = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		if res.Message != "" {
			s.pushSaveToast(res.Message)
		}
		s.loadGitHubIssueDetail(id, number, true)
		s.loadGitHubIssues(id, true)
	})
}

func firstNonEmptyUI(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

func ghRelativeTime(t time.Time, zh bool) string {
	if t.IsZero() {
		return ""
	}
	d := time.Since(t)
	if d < time.Minute {
		if zh {
			return "刚刚"
		}
		return "just now"
	}
	if d < time.Hour {
		m := int(d.Minutes())
		if zh {
			return fmt.Sprintf("%d 分钟前", m)
		}
		return fmt.Sprintf("%dm ago", m)
	}
	if d < 24*time.Hour {
		h := int(d.Hours())
		if zh {
			return fmt.Sprintf("%d 小时前", h)
		}
		return fmt.Sprintf("%dh ago", h)
	}
	days := int(d.Hours() / 24)
	if days < 30 {
		if zh {
			return fmt.Sprintf("%d 天前", days)
		}
		return fmt.Sprintf("%dd ago", days)
	}
	return t.Local().Format("2006-01-02")
}

