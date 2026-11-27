package ui

import (
	"context"
	"fmt"
	"path"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/field"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"
)

type ghPanelState struct {
	repoSlug    string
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
	prCheckLogOpen    map[string]bool
	prCheckLogLoading map[string]bool
	prFixingCI        bool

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
	if s.ctx == nil {
		pv.gh.prLoading = false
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
	if s.ctx == nil {
		pv.gh.prDetailLoading = false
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
						if pv.gh.prWatchAutoFix && !pv.gh.prFixingCI {
							t := domain.Thread{ID: id}
							s.triggerPRCheckFix(t, pv, res, "")
						}
					} else if res.CheckPendingCount == 0 && res.CheckPassCount > 0 {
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
	if _, ok := pv.gh.prCheckLogs[ch.Name]; ok {
		return
	}
	if s.ctx == nil {
		return
	}
	pv.gh.prCheckLogLoading[ch.Name] = true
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

	dispatch := func() {
		prompt := buildPRCheckFixPrompt(detail, targetCheck, pv.gh.prCheckLogs)
		toast := fmt.Sprintf("已将 PR #%d CI 修复任务派发给当前会话 Agent", detail.Number)
		if targetCheck != "" {
			toast = fmt.Sprintf("已将检查 %q 修复任务派发给 Agent", targetCheck)
		}
		s.dispatchPromptToSession(t.ID, prompt, toast)
	}

	if len(toFetch) == 0 || s.ctx == nil {
		dispatch()
		return
	}

	pv.gh.prFixingCI = true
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
			pv.gh.prFixingCI = false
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
		s.pushSaveToast(fmt.Sprintf("已提交 PR #%d 回复", number))
		return
	}
	pv.gh.prCommentSending = true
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
		s.pushSaveToast("已发送评审回复")
		return
	}
	pv.gh.prReplySending = true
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
		return
	}
	pv.gh.prActionBusy = true
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.pr.resolve_thread", app.GitHubResolveThreadParams{
		ThreadID:       tid,
		ProjectID:      pid,
		Repo:           pv.gh.repoSlug,
		ReviewThreadID: threadGraphID,
		Resolve:        resolve,
	}, &res, func(err error) {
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
		s.pushSaveToast(fmt.Sprintf("PR #%d 已合并", number))
		return
	}
	pv.gh.prMerging = true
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
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.pr.action", app.GitHubPRActionParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
		Action:    act,
	}, &res, func(err error) {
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
	if s.ctx == nil {
		pv.gh.issueLoading = false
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
			pv.gh.issueLoading = false
			pv.gh.issueLoaded = true
			if res.RepoSlug != "" {
				pv.gh.repoSlug = res.RepoSlug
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
	if s.ctx == nil {
		pv.gh.issueDetailLoading = false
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
			pv.gh.issueDetail.Comments = append(pv.gh.issueDetail.Comments, app.GitHubComment{
				ID:        "local-ic-" + domain.ID()[:8],
				Author:    "you",
				Body:      body,
				CreatedAt: time.Now(),
			})
		}
		pv.gh.issueCommentDraft = ""
		s.pushSaveToast(fmt.Sprintf("已在 Issue #%d 发表评论", number))
		return
	}
	pv.gh.issueCommentSending = true
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.issue.comment", app.GitHubCommentParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
		Body:      body,
	}, &res, func(err error) {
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
		return
	}
	pv.gh.issueActionBusy = true
	tid, pid := workspaceGitHubTarget(id)
	var res app.GitHubActionResult
	s.call("github.issue.state", app.GitHubIssueStateParams{
		ThreadID:  tid,
		ProjectID: pid,
		Repo:      pv.gh.repoSlug,
		Number:    number,
		Action:    act,
	}, &res, func(err error) {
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

// --- PR Panel View ---

func (s *desktop) prPanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	pv.gh.ensureDefaults()
	if !pv.gh.prLoaded && !pv.gh.prLoading && s.ctx != nil {
		s.loadGitHubPRs(t.ID, false)
	}

	if pv.gh.prSelected > 0 {
		s.prDetailView(c, p, t, pv)
		return
	}

	// Toolbar: filter pills + Create PR + Refresh
	ui.Column(c).Padding(8, 10).Gap(7).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
			filters := []struct{ id, label string }{
				{"open", s.tr("Open")},
				{"merged", s.tr("Merged")},
				{"closed", s.tr("Closed")},
				{"all", s.tr("All")},
			}
			ui.Row(c).Padding(2).Gap(2).Radius(8).Background(p.Surface).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
				for _, fl := range filters {
					f := fl
					active := pv.gh.prFilter == f.id
					btn := ui.ButtonBase(c.Key("pr-filter-"+f.id)).Label(f.label).
						Height(22).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					fg := p.TextMuted
					fw := 500
					if active {
						btn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
						fg = p.Text
						fw = 620
					} else if btn.Hovered() {
						btn.Background(p.SurfaceHover)
					}
					btn.Children(func() {
						ui.Text(c, f.label).FontSize(11).FontWeight(fw).TextColor(fg).SingleLine()
					}).OnClick(func() {
						if pv.gh.prFilter != f.id {
							pv.gh.prFilter = f.id
							s.loadGitHubPRs(t.ID, true)
						}
					})
				}
			})

			ui.Spacer(c)

			createBtn := ui.ButtonBase(c.Key("pr-toggle-create")).Label(s.tr("Create PR")).
				Height(24).Padding(0, 8).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if pv.gh.prCreating {
				createBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.4))
			} else if createBtn.Hovered() {
				createBtn.Background(p.SurfaceHover).Border(1, p.Border)
			} else {
				createBtn.Background(p.Surface).Border(1, p.BorderSubtle)
			}
			createBtn.Children(func() {
				ui.Icon(c, kubai.Plus()).FontSize(12).TextColor(p.Accent).Shrink(0)
				ui.Text(c, s.tr("Create PR")).FontSize(11).FontWeight(580).TextColor(p.Text).SingleLine()
			}).OnClick(func() { pv.gh.prCreating = !pv.gh.prCreating })

			toolbarIconBtn(c, p, "pr-refresh", s.tr("Refresh"), "", kubai.RefreshCw(), false, pv.gh.prLoading).
				OnClick(func() { s.loadGitHubPRs(t.ID, true) })
		})

		// Search + Repo editor row
		ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Children(func() {
				field.Input(c.Key("pr-search"), &pv.gh.prSearch, field.InputProps{
					Placeholder: s.tr("Filter PRs…"),
					Prefix:      kubai.Search(),
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Label(s.tr("Filter PRs…"))
			})
			repoBtn := ui.ButtonBase(c.Key("pr-edit-repo")).Label(s.tr("Change repository")).
				Height(26).Padding(0, 7).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
			if repoBtn.Hovered() || pv.gh.repoEdit {
				repoBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.45))
			}
			repoLbl := pv.gh.repoSlug
			if repoLbl == "" {
				repoLbl = "owner/repo"
			}
			repoBtn.Children(func() {
				ui.Icon(c, kubai.FolderGit2()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, repoLbl).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(120)
			}).OnClick(func() {
				pv.gh.repoEdit = !pv.gh.repoEdit
				if pv.gh.repoEdit {
					pv.gh.repoDraft = pv.gh.repoSlug
				}
			})
		})

		if pv.gh.repoEdit {
			s.renderGitHubRepoEditor(c, p, t, pv, true)
		}
	})

	if pv.gh.prCreating {
		s.renderCreatePRForm(c, p, t, pv)
	}

	if pv.gh.prLoaded && !pv.gh.ghAvailable && len(pv.gh.prList) == 0 {
		display.Empty(c, display.EmptyProps{
			Icon:        kubai.GitPullRequest(),
			Title:       s.tr("GitHub CLI required"),
			Description: firstNonEmptyUI(pv.gh.ghAuthErr, "安装 gh 并运行 gh auth login 即可管理 PR、评审、CI 检查与合并。"),
		})
		return
	}
	if pv.gh.prLoaded && !pv.gh.ghAuthed && pv.gh.ghAuthErr != "" && len(pv.gh.prList) == 0 {
		display.Empty(c, display.EmptyProps{
			Icon:        kubai.ShieldAlert(),
			Title:       s.tr("GitHub CLI required"),
			Description: pv.gh.ghAuthErr,
		})
		return
	}
	if pv.gh.prLoaded && pv.gh.repoSlug == "" && len(pv.gh.prList) == 0 {
		ui.Column(c).Grow(1).FillWidth().Padding(20, 16).Gap(10).Center().Children(func() {
			display.Empty(c, display.EmptyProps{
				Icon:        kubai.FolderGit2(),
				Title:       s.tr("No GitHub repository detected"),
				Description: s.tr("Enter owner/repo (e.g. owner/repo)"),
			})
			ui.Box(c).FillWidth().MaxWidth(320).Children(func() {
				s.renderGitHubRepoEditor(c, p, t, pv, true)
			})
		})
		return
	}

	query := strings.ToLower(strings.TrimSpace(pv.gh.prSearch))
	filtered := make([]app.GitHubPRSummary, 0, len(pv.gh.prList))
	for _, pr := range pv.gh.prList {
		if query != "" {
			hay := strings.ToLower(fmt.Sprintf("#%d %s %s %s %s", pr.Number, pr.Title, pr.HeadRef, pr.Author, strings.Join(pr.Labels, " ")))
			if !strings.Contains(hay, query) {
				continue
			}
		}
		filtered = append(filtered, pr)
	}

	if len(filtered) == 0 && !pv.gh.prLoading {
		display.Empty(c, display.EmptyProps{
			Icon:  kubai.GitPullRequest(),
			Title: s.tr("No pull requests found"),
		})
		return
	}

	ui.Scroll(c.Key("pr-list-scroll")).Grow(1).FillWidth().MinHeight(0).Padding(8, 10, 14, 10).Children(func() {
		ui.Column(c).FillWidth().Gap(7).Children(func() {
			for _, item := range filtered {
				pr := item
				card := ui.ButtonBase(c.Key(fmt.Sprintf("pr-card-%d", pr.Number))).Label(pr.Title).
					FillWidth().Padding(10, 11).Radius(10).Column().Gap(6).AlignItems(ui.Stretch).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				bdCol := p.BorderSubtle
				if pr.IsCurrentBranch {
					bdCol = p.Accent.Alpha(0.45)
				}
				if card.Hovered() {
					card.Background(p.SurfaceHover).Border(1, p.Accent.Alpha(0.55))
				} else {
					card.Background(p.SurfaceRaised).Border(1, bdCol)
				}
				card.Children(func() {
					// Top row: State icon + #num + title + current-branch pill
					ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Start).Children(func() {
						stCol := prStateColor(p, pr.State, pr.IsDraft)
						ui.Icon(c, kubai.GitPullRequest()).FontSize(14).TextColor(stCol).Margin(2, 0, 0, 0).Shrink(0)
						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Row(c).Gap(5).AlignItems(ui.Center).Children(func() {
								ui.Text(c, fmt.Sprintf("#%d", pr.Number)).Font(p.CodeFont).FontSize(11).FontWeight(620).TextColor(p.TextSubtle).SingleLine().Shrink(0)
								if pr.IsCurrentBranch {
									ui.Text(c, s.tr("Current branch")).FontSize(9.5).FontWeight(620).
										TextColor(p.Accent).Padding(1, 5).Radius(999).Background(p.AccentSurface).SingleLine().Shrink(0)
								}
								if pr.IsDraft {
									ui.Text(c, s.tr("Draft")).FontSize(9.5).FontWeight(580).
										TextColor(p.TextMuted).Padding(1, 5).Radius(999).Background(p.Surface).SingleLine().Shrink(0)
								}
								ui.Spacer(c)
								s.renderPRCheckSummaryPill(c, p, pr)
							})
							ui.Text(c, pr.Title).FontSize(12.5).FontWeight(600).TextColor(p.Text).LineHeight(1.35)
						})
					})

					// Branch & stats row
					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
						if pr.HeadRef != "" {
							branchTxt := pr.HeadRef
							if pr.BaseRef != "" {
								branchTxt += " → " + pr.BaseRef
							}
							ui.Text(c, branchTxt).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).
								SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						} else {
							ui.Spacer(c)
						}
						if pr.Additions > 0 || pr.Deletions > 0 {
							renderDiffDeltaPair(c, p, pr.Additions, pr.Deletions, 10.5, 600)
						}
					})

					// Meta row: author, review decision, comments, time
					ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Children(func() {
						if pr.Author != "" {
							ui.Text(c, "@"+pr.Author).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						}
						if pr.ReviewDecision != "" {
							s.renderReviewDecisionChip(c, p, pr.ReviewDecision)
						}
						if pr.CommentsCount > 0 {
							ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Icon(c, kubai.MessageSquare()).FontSize(10.5).TextColor(p.TextSubtle)
								ui.Text(c, fmt.Sprint(pr.CommentsCount)).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							})
						}
						ui.Spacer(c)
						if rel := ghRelativeTime(pr.UpdatedAt, s.isZH()); rel != "" {
							ui.Text(c, rel).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
						}
					})
				}).OnClick(func() {
					s.loadGitHubPRDetail(t.ID, pr.Number, false)
				})
			}
		})
	})
}

func (s *desktop) renderGitHubRepoEditor(c *ui.Context, p palette, t domain.Thread, pv *panelView, forPR bool) {
	ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Children(func() {
			field.Input(c.Key("gh-repo-override"), &pv.gh.repoDraft, field.InputProps{
				Placeholder: "owner/repo",
				Prefix:      kubai.FolderGit2(),
				Variant:     field.InputOutlined,
				Size:        ltheme.Small,
			}).Label("owner/repo").Font(p.CodeFont)
		})
		lobeBtn(c, p, "gh-repo-apply", s.tr("Connect repo"), btnOpts{
			Variant:  action.Primary,
			Size:     ltheme.Small,
			Disabled: strings.TrimSpace(pv.gh.repoDraft) == "",
		}).OnClick(func() {
			pv.gh.repoSlug = strings.TrimSpace(pv.gh.repoDraft)
			pv.gh.repoEdit = false
			if forPR {
				s.loadGitHubPRs(t.ID, true)
			} else {
				s.loadGitHubIssues(t.ID, true)
			}
		})
	})
}

func (s *desktop) renderCreatePRForm(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	ui.Column(c.Key("pr-create-form")).Padding(10, 12).Gap(7).Shrink(0).
		Background(p.Canvas.Alpha(0.75)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
			ui.Icon(c, kubai.GitPullRequest()).FontSize(13).TextColor(p.Accent)
			ui.Text(c, s.tr("New Pull Request")).FontSize(12).FontWeight(620).TextColor(p.Text).Grow(1)
			if pv.gh.branch != "" {
				ui.Text(c, pv.gh.branch).Font(p.CodeFont).FontSize(10.5).TextColor(p.Accent).
					Padding(1, 6).Radius(5).Background(p.AccentSurface).SingleLine()
			}
		})
		field.Input(c.Key("pr-create-title"), &pv.gh.prCreateTitle, field.InputProps{
			Placeholder: s.tr("PR title"),
			Variant:     field.InputOutlined,
			Size:        ltheme.Small,
		}).Label(s.tr("PR title"))
		field.Input(c.Key("pr-create-base"), &pv.gh.prCreateBase, field.InputProps{
			Placeholder: s.tr("Base branch (optional)"),
			Variant:     field.InputOutlined,
			Size:        ltheme.Small,
		}).Label(s.tr("Base branch (optional)")).Font(p.CodeFont)
		field.TextArea(c.Key("pr-create-body"), &pv.gh.prCreateBody, field.TextAreaProps{
			Placeholder: s.tr("Describe this pull request in Markdown…"),
			MinRows:     3,
		})
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			draftBtn := ui.ButtonBase(c.Key("pr-create-draft")).Label(s.tr("Create as draft")).
				Height(24).Padding(0, 7).Gap(5).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer)
			if pv.gh.prCreateDraft {
				draftBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.4))
			} else {
				draftBtn.Background(p.Surface).Border(1, p.BorderSubtle)
			}
			draftBtn.Children(func() {
				ic := kubai.CircleSlash()
				col := p.TextSubtle
				if pv.gh.prCreateDraft {
					ic = kubai.Check()
					col = p.Accent
				}
				ui.Icon(c, ic).FontSize(11).TextColor(col)
				ui.Text(c, s.tr("Create as draft")).FontSize(11).TextColor(p.Text).SingleLine()
			}).OnClick(func() { pv.gh.prCreateDraft = !pv.gh.prCreateDraft })

			ui.Spacer(c)
			lobeBtn(c, p, "pr-create-cancel", s.tr("Cancel"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
			}).OnClick(func() { pv.gh.prCreating = false })
			lobeBtn(c, p, "pr-create-submit", s.tr("Create PR"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Disabled: strings.TrimSpace(pv.gh.prCreateTitle) == "" || pv.gh.prCreateSending,
				Loading:  pv.gh.prCreateSending,
			}).OnClick(func() { s.createGitHubPR(t.ID, pv) })
		})
	})
}

func (s *desktop) prDetailView(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	detail := pv.gh.prDetail
	num := pv.gh.prSelected

	// Detail header bar: Back + #num + State + Watch CI toggle + Open URL + Refresh
	ui.Row(c).Padding(7, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		toolbarIconBtn(c, p, "pr-detail-back", s.tr("Back to PR list"), "", kubai.ChevronLeft(), false, false).OnClick(func() {
			pv.gh.prSelected = 0
		})
		ui.Text(c, fmt.Sprintf("#%d", num)).Font(p.CodeFont).FontSize(12).FontWeight(650).TextColor(p.Text).SingleLine().Shrink(0)
		if detail != nil {
			s.renderPRStateBadge(c, p, detail.State, detail.IsDraft)
		}
		ui.Spacer(c)

		// Watch CI continuous monitor toggle
		watching := pv.gh.prWatchEnabled && pv.gh.prWatchPR == num
		watchLbl := s.tr("Watch CI")
		if watching {
			watchLbl = s.tr("Watching CI")
		}
		watchBtn := ui.ButtonBase(c.Key("pr-watch-toggle")).Label(watchLbl).
			Height(24).Padding(0, 8).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		wFg := p.TextMuted
		if watching {
			watchBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
			wFg = p.Accent
		} else if watchBtn.Hovered() {
			watchBtn.Background(p.SurfaceHover).Border(1, p.Border)
			wFg = p.Text
		} else {
			watchBtn.Background(p.Surface).Border(1, p.BorderSubtle)
		}
		watchBtn.Children(func() {
			ui.Icon(c, kubai.Radar()).FontSize(12).TextColor(wFg).Shrink(0)
			ui.Text(c, watchLbl).FontSize(11).FontWeight(580).TextColor(wFg).SingleLine()
		}).OnClick(func() { s.togglePRWatch(t.ID, pv, num) })

		if detail != nil && detail.URL != "" {
			toolbarIconBtn(c, p, "pr-open-url", s.tr("Open on GitHub"), "", kubai.ExternalLink(), false, false).
				OnClick(func() { s.openFolderInOS(detail.URL) })
		}
		toolbarIconBtn(c, p, "pr-detail-refresh", s.tr("Refresh"), "", kubai.RefreshCw(), false, pv.gh.prDetailLoading).
			OnClick(func() { s.loadGitHubPRDetail(t.ID, num, false) })
	})

	if detail == nil || detail.Number != num {
		if pv.gh.prDetailLoading {
			ui.Column(c).Grow(1).FillWidth().Center().Padding(24).Gap(8).Children(func() {
				ui.Icon(c, kubai.LoaderCircle()).FontSize(20).TextColor(p.Accent)
				ui.Text(c, s.tr("Loading…")).FontSize(12).TextColor(p.TextSubtle)
			})
			return
		}
		display.Empty(c, display.EmptyProps{
			Icon:  kubai.GitPullRequest(),
			Title: fmt.Sprintf("PR #%d", num),
		})
		return
	}

	// Title + branch metadata + Sub-tabs
	ui.Column(c).Padding(10, 12, 0, 12).Gap(6).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Text(c, detail.Title).FontSize(13.5).FontWeight(650).TextColor(p.Text).LineHeight(1.35).Selectable()
		ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
			ui.Text(c, "@"+detail.Author).FontSize(11).FontWeight(560).TextColor(p.TextMuted).SingleLine().Shrink(0)
			ui.Text(c, detail.HeadRef+" → "+detail.BaseRef).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).
				Padding(1, 6).Radius(5).Background(p.Surface).SingleLine().Ellipsis("…").MinWidth(0)
			ui.Spacer(c)
			renderDiffDeltaPair(c, p, detail.Additions, detail.Deletions, 11, 600)
		})
		if len(detail.Labels) > 0 || detail.ReviewDecision != "" || len(detail.Reviewers) > 0 {
			ui.Row(c).FillWidth().Gap(5).Wrap().AlignItems(ui.Center).Children(func() {
				if detail.ReviewDecision != "" {
					s.renderReviewDecisionChip(c, p, detail.ReviewDecision)
				}
				for _, lb := range detail.Labels {
					ui.Text(c, lb).FontSize(10).FontWeight(550).TextColor(p.TextMuted).
						Padding(1, 6).Radius(999).Background(p.Surface).Border(1, p.BorderSubtle).SingleLine()
				}
				for _, rv := range detail.Reviewers {
					ui.Text(c, "Review: @"+rv).FontSize(10).TextColor(p.TextSubtle).
						Padding(1, 6).Radius(999).Background(p.Surface).SingleLine()
				}
			})
		}

		// Sub-tab bar: Overview & Discussion | Checks & Fix | Changed files
		discCount := len(detail.Comments) + len(detail.Reviews) + len(detail.ReviewThreads)
		subTabs := []struct {
			idx   int
			label string
			badge string
			alert bool
		}{
			{0, s.tr("Overview & Discussion"), countBadge(discCount), false},
			{1, s.tr("Checks & Fix"), countBadge(len(detail.Checks)), detail.CheckFailCount > 0},
			{2, s.tr("Changed files"), countBadge(len(detail.Files)), false},
		}
		ui.Row(c.Key("pr-subtabs")).FillWidth().Gap(4).AlignItems(ui.End).Children(func() {
			for _, st := range subTabs {
				tab := st
				active := pv.gh.prSubTab == tab.idx
				btn := ui.ButtonBase(c.Key(fmt.Sprintf("pr-subtab-%d", tab.idx))).Label(tab.label).
					Height(30).Padding(0, 8).Column().Justify(ui.SpaceBetween).AlignItems(ui.Center).
					Cursor(ui.CursorPointer)
				fg := p.TextMuted
				fw := 500
				if active {
					fg = p.Text
					fw = 620
				} else if btn.Hovered() {
					fg = p.Text
				}
				btn.Children(func() {
					ui.Row(c).Grow(1).Gap(5).AlignItems(ui.Center).Children(func() {
						ui.Text(c, tab.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
						if tab.badge != "" {
							bBg, bFg := p.SurfaceHover, p.TextMuted
							if tab.alert {
								bBg, bFg = p.DangerSurface, p.Danger
							} else if active {
								bBg, bFg = p.AccentSurface, p.Accent
							}
							ui.Text(c, tab.badge).FontSize(9.5).FontWeight(640).FontFeatures("tnum").
								TextColor(bFg).Padding(0, 4.5).Radius(999).Background(bBg).SingleLine()
						}
					})
					if active {
						ui.Box(c).FillWidth().Height(2).Radius(2, 2, 0, 0).Background(p.Accent)
					} else {
						ui.Box(c).FillWidth().Height(2)
					}
				}).OnClick(func() { pv.gh.prSubTab = tab.idx })
			}
		})
	})

	// Sub-tab body
	switch pv.gh.prSubTab {
	case 1:
		s.prChecksTab(c, p, t, pv, detail)
	case 2:
		s.prFilesTab(c, p, t, pv, detail)
	default:
		s.prOverviewTab(c, p, t, pv, detail)
	}

	// Sticky bottom Merge & PR Lifecycle Dock
	s.prMergeDock(c, p, t, pv, detail)
}

func (s *desktop) prOverviewTab(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	unresolved := countUnresolvedReviewThreads(detail)

	ui.Scroll(c.Key(fmt.Sprintf("pr-overview-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).Padding(10, 12, 16, 12).Children(func() {
		ui.Column(c).FillWidth().Gap(10).Children(func() {
			// Smart quick-repair action bar whenever CI fails, review comments remain, or merge conflicts exist
			if detail.CheckFailCount > 0 || unresolved > 0 || detail.Mergeable == "CONFLICTING" {
				ui.Row(c).FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
					if detail.CheckFailCount > 0 {
						lobeBtn(c, p, "pr-quick-fix-ci", fmt.Sprintf("%s (%d)", s.tr("Fix failed checks"), detail.CheckFailCount), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Wrench(),
							Loading: pv.gh.prFixingCI,
						}).OnClick(func() { s.triggerPRCheckFix(t, pv, *detail, "") })
					}
					if unresolved > 0 {
						lobeBtn(c, p, "pr-quick-fix-review", fmt.Sprintf("%s (%d)", s.tr("Fix review feedback"), unresolved), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.WandSparkles(),
						}).OnClick(func() {
							prompt := buildPRReviewFixPrompt(*detail)
							s.dispatchPromptToSession(t.ID, prompt, fmt.Sprintf("已将 PR #%d 的 %d 条评审意见派发给 Agent 修复", detail.Number, unresolved))
						})
					}
					if detail.Mergeable == "CONFLICTING" {
						lobeBtn(c, p, "pr-quick-fix-conflict", s.tr("Resolve conflicts"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.GitCompare(),
							Danger:  true,
						}).OnClick(func() {
							prompt := buildPRConflictFixPrompt(*detail)
							s.dispatchPromptToSession(t.ID, prompt, fmt.Sprintf("已派发 Agent 解决 PR #%d 合并冲突", detail.Number))
						})
					}
				})
			}

			// PR Body (Markdown rendered)
			ui.Column(c).FillWidth().Padding(11, 12).Radius(10).Gap(6).
				Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
				ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Icon(c, kubai.FileText()).FontSize(12.5).TextColor(p.Accent)
					ui.Text(c, s.tr("Description")).FontSize(11.5).FontWeight(620).TextColor(p.TextMuted)
					ui.Spacer(c)
					if rel := ghRelativeTime(detail.CreatedAt, s.isZH()); rel != "" {
						ui.Text(c, rel).FontSize(10.5).TextColor(p.TextSubtle)
					}
				})
				if strings.TrimSpace(detail.Body) == "" {
					ui.Text(c, s.tr("No description provided.")).FontSize(12).TextColor(p.TextSubtle)
				} else {
					s.chatMarkdown(c, t, fmt.Sprintf("pr-body-md-%d", detail.Number), detail.Body, lmarkdown.MarkdownProps{
						Variant:    lmarkdown.Default,
						FontSize:   12.5,
						LineHeight: 1.58,
					})
				}
			})

			// Inline Review Threads (file path, line, diff hunk, markdown replies, resolve/reply actions)
			if len(detail.ReviewThreads) > 0 {
				ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(4, 2, 0, 2).Children(func() {
					ui.Icon(c, kubai.Code()).FontSize(12.5).TextColor(p.Accent)
					ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Inline review threads"), len(detail.ReviewThreads))).
						FontSize(11.5).FontWeight(630).TextColor(p.TextMuted)
				})
				for ti, thItem := range detail.ReviewThreads {
					th := thItem
					thIdx := ti
					ui.Column(c.Key(fmt.Sprintf("pr-rthread-%d-%s", detail.Number, th.ID))).
						FillWidth().Padding(10, 11).Radius(10).Gap(7).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						// File & line + resolved toggle
						ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
							fileIconView(c, th.Path, 13)
							loc := th.Path
							ln := th.Line
							if ln == 0 {
								ln = th.OriginalLine
							}
							if ln > 0 {
								loc = fmt.Sprintf("%s:%d", th.Path, ln)
							}
							ui.Text(c, loc).Font(p.CodeFont).FontSize(11).FontWeight(580).TextColor(p.Text).
								SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							if th.IsOutdated {
								ui.Text(c, s.tr("Outdated")).FontSize(9.5).TextColor(p.TextSubtle).
									Padding(1, 5).Radius(999).Background(p.Surface).SingleLine().Shrink(0)
							}
							resLbl := s.tr("Unresolved")
							resBg, resFg := p.WarningSurface, p.Warning
							if th.IsResolved {
								resLbl = s.tr("Resolved")
								resBg, resFg = p.SuccessSurface, p.Success
							}
							resBtn := ui.ButtonBase(c.Key(fmt.Sprintf("pr-th-res-%d", thIdx))).Label(resLbl).
								Height(20).Padding(0, 6).Radius(999).Center().Shrink(0).
								Background(resBg).Border(1, resFg.Alpha(0.28)).Cursor(ui.CursorPointer)
							resBtn.Children(func() {
								ui.Text(c, resLbl).FontSize(9.5).FontWeight(620).TextColor(resFg).SingleLine()
							}).OnClick(func() {
								s.togglePRReviewThreadResolve(t.ID, pv, detail.Number, th.ID, !th.IsResolved)
							})
							tip := s.tr("Resolve")
							if th.IsResolved {
								tip = s.tr("Unresolve")
							}
							overlay.Tooltip(c, resBtn, tip, overlay.TooltipProps{})
						})

						// Diff hunk snippet
						if strings.TrimSpace(th.DiffHunk) != "" {
							ui.Box(c).FillWidth().Padding(6, 8).Radius(7).Background(p.CodeBg).Border(1, p.BorderSubtle).Children(func() {
								ui.Text(c, th.DiffHunk).Font(p.CodeFont).FontSize(10.5).LineHeight(1.42).TextColor(p.TextMuted).Selectable()
							})
						}

						// Thread comments (Markdown)
						for ci, cm := range th.Comments {
							ui.Column(c.Key(fmt.Sprintf("pr-th-c-%d-%d", thIdx, ci))).FillWidth().Gap(3).
								Padding(4, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle.Alpha(0.6)).Children(func() {
								ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
									ui.Text(c, "@"+cm.Author).FontSize(11).FontWeight(620).TextColor(p.Text).SingleLine()
									ui.Spacer(c)
									ui.Text(c, ghRelativeTime(cm.CreatedAt, s.isZH())).FontSize(10).TextColor(p.TextSubtle).SingleLine()
								})
								s.chatMarkdown(c, t, fmt.Sprintf("pr-th-md-%d-%s-%d", detail.Number, th.ID, ci), cm.Body, lmarkdown.MarkdownProps{
									Variant:    lmarkdown.Default,
									FontSize:   12,
									LineHeight: 1.54,
								})
							})
						}

						// Inline thread reply toggle & box
						if pv.gh.prReplyThreadID == th.ID {
							ui.Column(c).FillWidth().Gap(6).Padding(4, 0, 0, 0).Children(func() {
								field.TextArea(c.Key("pr-reply-ta-"+th.ID), &pv.gh.prReplyDraft, field.TextAreaProps{
									Placeholder: s.tr("Write a reply in Markdown…"),
									MinRows:     2,
								})
								ui.Row(c).Gap(6).Justify(ui.End).Children(func() {
									lobeBtn(c, p, "pr-reply-cancel-"+th.ID, s.tr("Cancel"), btnOpts{
										Variant: action.Default,
										Size:    ltheme.Small,
									}).OnClick(func() {
										pv.gh.prReplyThreadID = ""
										pv.gh.prReplyDraft = ""
									})
									lobeBtn(c, p, "pr-reply-send-"+th.ID, s.tr("Reply"), btnOpts{
										Variant:  action.Primary,
										Size:     ltheme.Small,
										Icon:     kubai.SendHorizontal(),
										Disabled: strings.TrimSpace(pv.gh.prReplyDraft) == "" || pv.gh.prReplySending,
										Loading:  pv.gh.prReplySending,
									}).OnClick(func() {
										s.submitPRThreadReply(t.ID, pv, detail.Number, th.ID)
									})
								})
							})
						} else {
							replyBtn := ui.ButtonBase(c.Key("pr-reply-open-"+th.ID)).Label(s.tr("Reply to thread")).
								Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).AlignSelf(ui.Start).
								Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
							if replyBtn.Hovered() {
								replyBtn.Background(p.SurfaceHover)
							}
							replyBtn.Children(func() {
								ui.Icon(c, kubai.MessageSquare()).FontSize(11).TextColor(p.IconMuted)
								ui.Text(c, s.tr("Reply to thread")).FontSize(10.5).FontWeight(550).TextColor(p.TextMuted).SingleLine()
							}).OnClick(func() {
								pv.gh.prReplyThreadID = th.ID
								pv.gh.prReplyDraft = ""
							})
						}
					})
				}
			}

			// Reviews summary cards
			if len(detail.Reviews) > 0 {
				ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(4, 2, 0, 2).Children(func() {
					ui.Icon(c, kubai.ShieldCheck()).FontSize(12.5).TextColor(p.Accent)
					ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Reviews"), len(detail.Reviews))).
						FontSize(11.5).FontWeight(630).TextColor(p.TextMuted)
				})
				for ri, rvItem := range detail.Reviews {
					rv := rvItem
					ui.Column(c.Key(fmt.Sprintf("pr-rev-%d-%d", detail.Number, ri))).
						FillWidth().Padding(9, 11).Radius(10).Gap(5).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "@"+rv.Author).FontSize(11.5).FontWeight(620).TextColor(p.Text).SingleLine()
							s.renderReviewDecisionChip(c, p, rv.State)
							ui.Spacer(c)
							ui.Text(c, ghRelativeTime(rv.SubmittedAt, s.isZH())).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
						if strings.TrimSpace(rv.Body) != "" {
							s.chatMarkdown(c, t, fmt.Sprintf("pr-rev-md-%d-%d", detail.Number, ri), rv.Body, lmarkdown.MarkdownProps{
								Variant:    lmarkdown.Default,
								FontSize:   12,
								LineHeight: 1.56,
							})
						}
					})
				}
			}

			// General PR Comments
			ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(4, 2, 0, 2).Children(func() {
				ui.Icon(c, kubai.MessageSquare()).FontSize(12.5).TextColor(p.Accent)
				ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Discussion"), len(detail.Comments))).
					FontSize(11.5).FontWeight(630).TextColor(p.TextMuted)
			})
			if len(detail.Comments) == 0 && len(detail.Reviews) == 0 && len(detail.ReviewThreads) == 0 {
				ui.Text(c, s.tr("No comments yet")).FontSize(12).TextColor(p.TextSubtle).Padding(0, 4)
			}
			for ci, cmItem := range detail.Comments {
				cm := cmItem
				ui.Column(c.Key(fmt.Sprintf("pr-comment-%d-%d", detail.Number, ci))).
					FillWidth().Padding(9, 11).Radius(10).Gap(5).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						ui.Text(c, "@"+cm.Author).FontSize(11.5).FontWeight(620).TextColor(p.Text).SingleLine()
						if cm.AuthorAssociation != "" && cm.AuthorAssociation != "NONE" {
							ui.Text(c, strings.ToLower(cm.AuthorAssociation)).FontSize(9.5).TextColor(p.TextSubtle).
								Padding(1, 5).Radius(999).Background(p.Surface).SingleLine()
						}
						ui.Spacer(c)
						ui.Text(c, ghRelativeTime(cm.CreatedAt, s.isZH())).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					})
					s.chatMarkdown(c, t, fmt.Sprintf("pr-cm-md-%d-%d", detail.Number, ci), cm.Body, lmarkdown.MarkdownProps{
						Variant:    lmarkdown.Default,
						FontSize:   12,
						LineHeight: 1.56,
					})
				})
			}

			// Inline Comment / Review Composer with Markdown Preview toggle
			ui.Column(c.Key("pr-composer")).FillWidth().Padding(10, 11).Radius(10).Gap(7).
				Background(p.Canvas.Alpha(0.75)).Border(1, p.Border).Children(func() {
				ui.Row(c).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
					modes := []struct{ id, label string }{
						{"COMMENT", s.tr("Comment")},
						{"APPROVE", s.tr("Approve")},
						{"REQUEST_CHANGES", s.tr("Request changes")},
					}
					for _, md := range modes {
						m := md
						act := pv.gh.prReviewMode == m.id
						mb := ui.ButtonBase(c.Key("pr-revmode-"+m.id)).Label(m.label).
							Height(22).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer)
						fg := p.TextMuted
						if act {
							mb.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.4))
							fg = p.Accent
						} else if mb.Hovered() {
							mb.Background(p.SurfaceHover)
						} else {
							mb.Background(p.Surface).Border(1, p.BorderSubtle)
						}
						mb.Children(func() {
							ui.Text(c, m.label).FontSize(10.5).FontWeight(580).TextColor(fg).SingleLine()
						}).OnClick(func() { pv.gh.prReviewMode = m.id })
					}
					ui.Spacer(c)
					prevToggle := ui.ButtonBase(c.Key("pr-compose-prev")).Label(s.tr("Preview")).
						Height(22).Padding(0, 6).Gap(3).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if pv.gh.prCommentPreview {
						prevToggle.Background(p.AccentSurface)
					} else if prevToggle.Hovered() {
						prevToggle.Background(p.SurfaceHover)
					}
					prevToggle.Children(func() {
						ic := kubai.Eye()
						lbl := s.tr("Preview")
						if pv.gh.prCommentPreview {
							ic = kubai.Code()
							lbl = s.tr("Edit")
						}
						ui.Icon(c, ic).FontSize(11).TextColor(p.TextMuted)
						ui.Text(c, lbl).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() { pv.gh.prCommentPreview = !pv.gh.prCommentPreview })
				})

				if pv.gh.prCommentPreview {
					ui.Box(c).FillWidth().MinHeight(64).Padding(8, 10).Radius(8).Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						if strings.TrimSpace(pv.gh.prCommentDraft) == "" {
							ui.Text(c, s.tr("Empty Markdown document")).FontSize(11.5).TextColor(p.TextSubtle)
						} else {
							s.chatMarkdown(c, t, fmt.Sprintf("pr-draft-prev-%d", detail.Number), pv.gh.prCommentDraft, lmarkdown.MarkdownProps{
								Variant:    lmarkdown.Default,
								FontSize:   12,
								LineHeight: 1.56,
							})
						}
					})
				} else {
					field.TextArea(c.Key("pr-comment-ta"), &pv.gh.prCommentDraft, field.TextAreaProps{
						Placeholder: s.tr("Write a comment or review in Markdown…"),
						MinRows:     3,
					})
				}

				ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
					canSubmit := pv.gh.prReviewMode == "APPROVE" || strings.TrimSpace(pv.gh.prCommentDraft) != ""
					lobeBtn(c, p, "pr-comment-submit", s.tr("Submit"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.SendHorizontal(),
						Disabled: !canSubmit || pv.gh.prCommentSending,
						Loading:  pv.gh.prCommentSending,
					}).OnClick(func() { s.submitPRCommentOrReview(t.ID, pv, detail.Number) })
				})
			})
		})
	})
}

func (s *desktop) prChecksTab(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	ui.Scroll(c.Key(fmt.Sprintf("pr-checks-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).Padding(10, 12, 16, 12).Children(func() {
		ui.Column(c).FillWidth().Gap(10).Children(func() {
			// Monitor & Auto-Repair Control Card
			ui.Column(c).FillWidth().Padding(11, 12).Radius(10).Gap(8).
				Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					stIcon := kubai.CircleCheck()
					stCol := p.Success
					stTitle := s.tr("All checks passed")
					switch detail.CheckSummary {
					case "fail":
						stIcon, stCol, stTitle = kubai.CircleAlert(), p.Danger, s.tr("Checks failing")
					case "pending":
						stIcon, stCol, stTitle = kubai.Clock(), p.Warning, s.tr("Checks in progress")
					case "none":
						stIcon, stCol, stTitle = kubai.CircleHelp(), p.TextSubtle, s.tr("No CI checks reported")
					}
					ui.Icon(c, stIcon).FontSize(15).TextColor(stCol).Shrink(0)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Text(c, stTitle).FontSize(12.5).FontWeight(630).TextColor(p.Text).SingleLine()
						counts := fmt.Sprintf("✓ %d  ·  × %d  ·  ● %d", detail.CheckPassCount, detail.CheckFailCount, detail.CheckPendingCount)
						if !pv.gh.prWatchLastAt.IsZero() {
							counts += "  ·  " + pv.gh.prWatchLastAt.Local().Format("15:04:05")
						}
						ui.Text(c, counts).Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					})
				})

				ui.Row(c).FillWidth().Gap(7).Wrap().AlignItems(ui.Center).Children(func() {
					watching := pv.gh.prWatchEnabled && pv.gh.prWatchPR == detail.Number
					watchLbl := s.tr("Watch CI")
					if watching {
						watchLbl = s.tr("Watching CI")
					}
					lobeBtn(c, p, "pr-chk-watch", watchLbl, btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.Radar(),
					}).OnClick(func() { s.togglePRWatch(t.ID, pv, detail.Number) })

					// Auto-fix toggle when watching
					afBtn := ui.ButtonBase(c.Key("pr-chk-autofix")).Label(s.tr("Auto-fix on CI failure")).
						Height(24).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if pv.gh.prWatchAutoFix {
						afBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.4))
					} else {
						afBtn.Background(p.Surface).Border(1, p.BorderSubtle)
					}
					afBtn.Children(func() {
						ic := kubai.CircleSlash()
						col := p.TextSubtle
						if pv.gh.prWatchAutoFix {
							ic = kubai.Check()
							col = p.Accent
						}
						ui.Icon(c, ic).FontSize(11).TextColor(col)
						ui.Text(c, s.tr("Auto-fix on CI failure")).FontSize(11).TextColor(p.Text).SingleLine()
					}).OnClick(func() { pv.gh.prWatchAutoFix = !pv.gh.prWatchAutoFix })

					if detail.CheckFailCount > 0 {
						lobeBtn(c, p, "pr-chk-fix-all", s.tr("Fix failed checks"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Wrench(),
							Loading: pv.gh.prFixingCI,
						}).OnClick(func() { s.triggerPRCheckFix(t, pv, *detail, "") })
					}
				})
			})

			if len(detail.Checks) == 0 {
				display.Empty(c, display.EmptyProps{
					Icon:  kubai.ListChecks(),
					Title: s.tr("No CI checks reported"),
				})
				return
			}

			for i, chkItem := range detail.Checks {
				ch := chkItem
				isFail := prCheckIsFail(ch)
				isPass := prCheckIsPass(ch)
				icon := kubai.Clock()
				icCol := p.Warning
				if isFail {
					icon, icCol = kubai.CircleAlert(), p.Danger
				} else if isPass {
					icon, icCol = kubai.CircleCheck(), p.Success
				}

				ui.Column(c.Key(fmt.Sprintf("pr-chk-row-%d-%s", i, ch.Name))).
					FillWidth().Padding(9, 11).Radius(10).Gap(6).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Children(func() {
						ui.Icon(c, icon).FontSize(14).TextColor(icCol).Shrink(0)
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							ui.Text(c, ch.Name).FontSize(12).FontWeight(590).TextColor(p.Text).SingleLine().Ellipsis("…")
							meta := ch.Workflow
							if !ch.StartedAt.IsZero() && !ch.CompletedAt.IsZero() && ch.CompletedAt.After(ch.StartedAt) {
								dur := ch.CompletedAt.Sub(ch.StartedAt).Round(time.Second)
								if meta != "" {
									meta += " · "
								}
								meta += dur.String()
							}
							if meta != "" {
								ui.Text(c, meta).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							}
						})
						if ch.DetailsURL != "" {
							toolbarIconBtn(c, p, fmt.Sprintf("pr-chk-ext-%d", i), s.tr("Open on GitHub"), "", kubai.ExternalLink(), false, false).
								OnClick(func() { s.openFolderInOS(ch.DetailsURL) })
						}
					})

					if strings.TrimSpace(ch.Summary) != "" {
						ui.Text(c, strings.TrimSpace(ch.Summary)).FontSize(11).TextColor(p.TextMuted).LineHeight(1.42)
					}

					if isFail {
						logOpen := pv.gh.prCheckLogOpen[ch.Name]
						logLoading := pv.gh.prCheckLogLoading[ch.Name]
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							logLbl := s.tr("View failed log")
							if logOpen {
								logLbl = s.tr("Hide log")
							}
							lobeBtn(c, p, fmt.Sprintf("pr-chk-log-%d", i), logLbl, btnOpts{
								Variant: action.Default,
								Size:    ltheme.Small,
								Icon:    kubai.ScrollText(),
								Loading: logLoading,
							}).OnClick(func() {
								if logOpen {
									pv.gh.prCheckLogOpen[ch.Name] = false
								} else {
									s.loadPRCheckLog(t.ID, pv, ch)
								}
							})
							lobeBtn(c, p, fmt.Sprintf("pr-chk-fix-%d", i), s.tr("Fix this check"), btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.Wrench(),
								Loading: pv.gh.prFixingCI,
							}).OnClick(func() { s.triggerPRCheckFix(t, pv, *detail, ch.Name) })
						})

						if logOpen {
							logText := pv.gh.prCheckLogs[ch.Name]
							if logText == "" && logLoading {
								logText = s.tr("Loading…")
							}
							ui.Scroll(c.Key(fmt.Sprintf("pr-chk-log-box-%d", i))).FillWidth().MaxHeight(220).
								Padding(8, 10).Radius(8).Background(p.CodeBg).Border(1, p.BorderSubtle).Children(func() {
								ui.Text(c, logText).Font(p.CodeFont).FontSize(10.5).LineHeight(1.45).TextColor(p.TextMuted).Selectable()
							})
						}
					}
				})
			}
		})
	})
}

func (s *desktop) prFilesTab(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	if len(detail.Files) == 0 {
		display.Empty(c, display.EmptyProps{
			Icon:  kubai.FileDiff(),
			Title: s.tr("No changed files"),
		})
		return
	}
	ui.Scroll(c.Key(fmt.Sprintf("pr-files-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).Padding(8, 10, 14, 10).Children(func() {
		ui.Column(c).FillWidth().Gap(3).Children(func() {
			for i, fItem := range detail.Files {
				f := fItem
				base := path.Base(f.Path)
				dir := path.Dir(f.Path)
				row := ui.ButtonBase(c.Key(fmt.Sprintf("pr-file-%d-%s", i, f.Path))).Label(f.Path).
					FillWidth().MinHeight(36).Padding(5, 9).Gap(8).Radius(7).Justify(ui.Start).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if row.Hovered() {
					row.Background(p.SidebarRowHover)
				}
				row.Children(func() {
					stChar := "M"
					switch strings.ToLower(f.Status) {
					case "added":
						stChar = "A"
					case "deleted", "removed":
						stChar = "D"
					case "renamed":
						stChar = "R"
					}
					stBg, stFg := gitStatusPalette(p, stChar)
					ui.Box(c).MinWidth(18).Height(18).Padding(0, 4).Radius(5).Center().Shrink(0).
						Background(stBg).Border(1, stFg.Alpha(0.24)).Children(func() {
						ui.Text(c, stChar).Font(p.CodeFont).FontSize(10).FontWeight(680).TextColor(stFg).SingleLine()
					})
					fileIconView(c, f.Path, 14)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Text(c, base).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
						if dir != "." && dir != "" {
							ui.Text(c, dir).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						}
					})
					renderDiffDeltaPair(c, p, f.Additions, f.Deletions, 10.5, 580)
				}).OnClick(func() {
					s.openWorkspacePage(wsPageFiles)
					s.openFile(t.ID, f.Path)
				})
			}
		})
	})
}

func (s *desktop) prMergeDock(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	ui.Column(c.Key("pr-merge-dock")).FillWidth().Padding(9, 11).Gap(7).Shrink(0).
		Background(p.Canvas.Alpha(0.72)).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		if detail.State == "MERGED" {
			ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.CircleCheck()).FontSize(14).TextColor(p.Success)
				ui.Text(c, fmt.Sprintf("PR #%d %s", detail.Number, s.tr("Merged"))).FontSize(12).FontWeight(600).TextColor(p.Success)
			})
			return
		}
		if detail.State == "CLOSED" {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.CircleSlash()).FontSize(14).TextColor(p.TextSubtle)
				ui.Text(c, fmt.Sprintf("PR #%d %s", detail.Number, s.tr("Closed"))).FontSize(12).TextColor(p.TextMuted).Grow(1)
				lobeBtn(c, p, "pr-reopen", s.tr("Reopen PR"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Loading: pv.gh.prActionBusy,
				}).OnClick(func() { s.runGitHubPRAction(t.ID, pv, detail.Number, "reopen") })
			})
			return
		}

		// Mergeability status banner row
		stIcon := kubai.CircleCheck()
		stCol := p.Success
		stTxt := s.tr("Mergeable")
		switch {
		case detail.Mergeable == "CONFLICTING" || detail.MergeStateStatus == "DIRTY":
			stIcon, stCol, stTxt = kubai.TriangleAlert(), p.Danger, s.tr("Has merge conflicts")
		case detail.MergeStateStatus == "BEHIND":
			stIcon, stCol, stTxt = kubai.Clock(), p.Warning, s.tr("Branch behind base")
		case detail.MergeStateStatus == "BLOCKED" || detail.MergeStateStatus == "UNSTABLE" || detail.CheckFailCount > 0:
			stIcon, stCol, stTxt = kubai.ShieldAlert(), p.Warning, s.tr("Merge blocked")
		}
		ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, stIcon).FontSize(13).TextColor(stCol).Shrink(0)
			ui.Text(c, stTxt).FontSize(11.5).FontWeight(590).TextColor(stCol).Grow(1).MinWidth(0).SingleLine()
			if detail.MergeStateStatus == "BEHIND" {
				lobeBtn(c, p, "pr-update-branch", s.tr("Update branch"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Loading: pv.gh.prActionBusy,
				}).OnClick(func() { s.runGitHubPRAction(t.ID, pv, detail.Number, "update_branch") })
			}
		})

		// Merge method selector + Delete branch toggle + Merge CTA
		ui.Row(c).FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
			methods := []struct{ id, label string }{
				{"squash", "Squash"},
				{"merge", "Merge"},
				{"rebase", "Rebase"},
			}
			ui.Row(c).Padding(2).Gap(2).Radius(7).Background(p.Surface).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
				for _, mt := range methods {
					m := mt
					act := pv.gh.prMergeMethod == m.id
					btn := ui.ButtonBase(c.Key("pr-merge-m-"+m.id)).Label(m.label).
						Height(21).Padding(0, 7).Radius(5).Center().Cursor(ui.CursorPointer)
					fg := p.TextMuted
					if act {
						btn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
						fg = p.Text
					}
					btn.Children(func() {
						ui.Text(c, m.label).FontSize(10.5).FontWeight(580).TextColor(fg).SingleLine()
					}).OnClick(func() { pv.gh.prMergeMethod = m.id })
				}
			})

			delBtn := ui.ButtonBase(c.Key("pr-merge-delbr")).Label(s.tr("Delete branch")).
				Height(24).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer)
			if pv.gh.prDeleteBranch {
				delBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.4))
			} else {
				delBtn.Background(p.Surface).Border(1, p.BorderSubtle)
			}
			delBtn.Children(func() {
				ic := kubai.CircleSlash()
				col := p.TextSubtle
				if pv.gh.prDeleteBranch {
					ic = kubai.Check()
					col = p.Accent
				}
				ui.Icon(c, ic).FontSize(10.5).TextColor(col)
				ui.Text(c, s.tr("Delete branch")).FontSize(10.5).TextColor(p.Text).SingleLine()
			}).OnClick(func() { pv.gh.prDeleteBranch = !pv.gh.prDeleteBranch })

			ui.Spacer(c)

			lobeBtn(c, p, "pr-merge-btn", s.tr("Merge PR"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     kubai.GitPullRequest(),
				Disabled: detail.IsDraft || detail.Mergeable == "CONFLICTING" || pv.gh.prMerging,
				Loading:  pv.gh.prMerging,
			}).OnClick(func() {
				methodName := strings.ToUpper(pv.gh.prMergeMethod)
				s.ask(fmt.Sprintf("%s (#%d · %s)", s.tr("Confirm merge PR"), detail.Number, methodName), func() {
					s.mergeGitHubPR(t.ID, pv, detail.Number)
				})
			})
		})

		// Secondary lifecycle actions: Ready/Draft, Checkout, Close
		ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
			if detail.IsDraft {
				lobeBtn(c, p, "pr-ready-btn", s.tr("Ready for review"), btnOpts{
					Variant: action.Text,
					Size:    ltheme.Small,
					Loading: pv.gh.prActionBusy,
				}).OnClick(func() { s.runGitHubPRAction(t.ID, pv, detail.Number, "ready") })
			} else {
				lobeBtn(c, p, "pr-draft-btn", s.tr("Convert to draft"), btnOpts{
					Variant: action.Text,
					Size:    ltheme.Small,
					Loading: pv.gh.prActionBusy,
				}).OnClick(func() { s.runGitHubPRAction(t.ID, pv, detail.Number, "draft") })
			}
			lobeBtn(c, p, "pr-checkout-btn", s.tr("Checkout PR"), btnOpts{
				Variant: action.Text,
				Size:    ltheme.Small,
				Loading: pv.gh.prActionBusy,
			}).OnClick(func() { s.runGitHubPRAction(t.ID, pv, detail.Number, "checkout") })
			ui.Spacer(c)
			lobeBtn(c, p, "pr-close-btn", s.tr("Close PR"), btnOpts{
				Variant: action.Text,
				Size:    ltheme.Small,
				Danger:  true,
				Loading: pv.gh.prActionBusy,
			}).OnClick(func() {
				s.ask(fmt.Sprintf("%s #%d?", s.tr("Close PR"), detail.Number), func() {
					s.runGitHubPRAction(t.ID, pv, detail.Number, "close")
				})
			})
		})
	})
}

// --- Issue Panel View ---

func (s *desktop) issuePanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	pv.gh.ensureDefaults()
	if !pv.gh.issueLoaded && !pv.gh.issueLoading && s.ctx != nil {
		s.loadGitHubIssues(t.ID, false)
	}

	if pv.gh.issueSelected > 0 {
		s.issueDetailView(c, p, t, pv)
		return
	}

	ui.Column(c).Padding(8, 10).Gap(7).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
			filters := []struct{ id, label string }{
				{"open", s.tr("Open")},
				{"closed", s.tr("Closed")},
				{"all", s.tr("All")},
			}
			ui.Row(c).Padding(2).Gap(2).Radius(8).Background(p.Surface).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
				for _, fl := range filters {
					f := fl
					active := pv.gh.issueFilter == f.id
					btn := ui.ButtonBase(c.Key("issue-filter-"+f.id)).Label(f.label).
						Height(22).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer)
					fg := p.TextMuted
					fw := 500
					if active {
						btn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
						fg = p.Text
						fw = 620
					} else if btn.Hovered() {
						btn.Background(p.SurfaceHover)
					}
					btn.Children(func() {
						ui.Text(c, f.label).FontSize(11).FontWeight(fw).TextColor(fg).SingleLine()
					}).OnClick(func() {
						if pv.gh.issueFilter != f.id {
							pv.gh.issueFilter = f.id
							s.loadGitHubIssues(t.ID, true)
						}
					})
				}
			})

			ui.Spacer(c)

			toolbarIconBtn(c, p, "issue-refresh", s.tr("Refresh"), "", kubai.RefreshCw(), false, pv.gh.issueLoading).
				OnClick(func() { s.loadGitHubIssues(t.ID, true) })
		})

		ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Children(func() {
				field.Input(c.Key("issue-search"), &pv.gh.issueSearch, field.InputProps{
					Placeholder: s.tr("Filter issues…"),
					Prefix:      kubai.Search(),
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Label(s.tr("Filter issues…"))
			})
			repoBtn := ui.ButtonBase(c.Key("issue-edit-repo")).Label(s.tr("Change repository")).
				Height(26).Padding(0, 7).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
			if repoBtn.Hovered() || pv.gh.repoEdit {
				repoBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.45))
			}
			repoLbl := pv.gh.repoSlug
			if repoLbl == "" {
				repoLbl = "owner/repo"
			}
			repoBtn.Children(func() {
				ui.Icon(c, kubai.FolderGit2()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, repoLbl).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(120)
			}).OnClick(func() {
				pv.gh.repoEdit = !pv.gh.repoEdit
				if pv.gh.repoEdit {
					pv.gh.repoDraft = pv.gh.repoSlug
				}
			})
		})

		if pv.gh.repoEdit {
			s.renderGitHubRepoEditor(c, p, t, pv, false)
		}
	})

	if pv.gh.issueLoaded && pv.gh.repoSlug == "" && len(pv.gh.issueList) == 0 {
		ui.Column(c).Grow(1).FillWidth().Padding(20, 16).Gap(10).Center().Children(func() {
			display.Empty(c, display.EmptyProps{
				Icon:        kubai.FolderGit2(),
				Title:       s.tr("No GitHub repository detected"),
				Description: s.tr("Enter owner/repo (e.g. owner/repo)"),
			})
			ui.Box(c).FillWidth().MaxWidth(320).Children(func() {
				s.renderGitHubRepoEditor(c, p, t, pv, false)
			})
		})
		return
	}

	query := strings.ToLower(strings.TrimSpace(pv.gh.issueSearch))
	filtered := make([]app.GitHubIssueSummary, 0, len(pv.gh.issueList))
	for _, it := range pv.gh.issueList {
		if query != "" {
			hay := strings.ToLower(fmt.Sprintf("#%d %s %s %s", it.Number, it.Title, it.Author, strings.Join(it.Labels, " ")))
			if !strings.Contains(hay, query) {
				continue
			}
		}
		filtered = append(filtered, it)
	}

	if len(filtered) == 0 && !pv.gh.issueLoading {
		display.Empty(c, display.EmptyProps{
			Icon:  kubai.CircleAlert(),
			Title: s.tr("No issues found"),
		})
		return
	}

	ui.Scroll(c.Key("issue-list-scroll")).Grow(1).FillWidth().MinHeight(0).Padding(8, 10, 14, 10).Children(func() {
		ui.Column(c).FillWidth().Gap(7).Children(func() {
			for _, item := range filtered {
				iss := item
				card := ui.ButtonBase(c.Key(fmt.Sprintf("issue-card-%d", iss.Number))).Label(iss.Title).
					FillWidth().Padding(10, 11).Radius(10).Column().Gap(6).AlignItems(ui.Stretch).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if card.Hovered() {
					card.Background(p.SurfaceHover).Border(1, p.Accent.Alpha(0.55))
				} else {
					card.Background(p.SurfaceRaised).Border(1, p.BorderSubtle)
				}
				card.Children(func() {
					ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Start).Children(func() {
						stIc := kubai.CircleAlert()
						stCol := p.Success
						if iss.State == "closed" {
							stIc, stCol = kubai.CircleCheck(), p.Accent
						}
						ui.Icon(c, stIc).FontSize(13.5).TextColor(stCol).Margin(2, 0, 0, 0).Shrink(0)
						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Text(c, fmt.Sprintf("#%d", iss.Number)).Font(p.CodeFont).FontSize(11).FontWeight(620).TextColor(p.TextSubtle).SingleLine()
								ui.Spacer(c)
								if iss.CommentsCount > 0 {
									ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
										ui.Icon(c, kubai.MessageSquare()).FontSize(10.5).TextColor(p.TextSubtle)
										ui.Text(c, fmt.Sprint(iss.CommentsCount)).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									})
								}
							})
							ui.Text(c, iss.Title).FontSize(12.5).FontWeight(600).TextColor(p.Text).LineHeight(1.35)
						})
					})
					if len(iss.Labels) > 0 {
						ui.Row(c).FillWidth().Gap(4).Wrap().Children(func() {
							for _, lb := range iss.Labels {
								ui.Text(c, lb).FontSize(9.5).FontWeight(560).TextColor(p.TextMuted).
									Padding(1, 6).Radius(999).Background(p.Surface).Border(1, p.BorderSubtle).SingleLine()
							}
						})
					}
					ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
						if iss.Author != "" {
							ui.Text(c, "@"+iss.Author).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						}
						ui.Spacer(c)
						if rel := ghRelativeTime(iss.UpdatedAt, s.isZH()); rel != "" {
							ui.Text(c, rel).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						}
					})
				}).OnClick(func() {
					s.loadGitHubIssueDetail(t.ID, iss.Number, false)
				})
			}
		})
	})
}

func (s *desktop) issueDetailView(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	detail := pv.gh.issueDetail
	num := pv.gh.issueSelected

	ui.Row(c).Padding(7, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		toolbarIconBtn(c, p, "issue-detail-back", s.tr("Back to Issue list"), "", kubai.ChevronLeft(), false, false).OnClick(func() {
			pv.gh.issueSelected = 0
		})
		ui.Text(c, fmt.Sprintf("#%d", num)).Font(p.CodeFont).FontSize(12).FontWeight(650).TextColor(p.Text).SingleLine()
		if detail != nil {
			lbl := s.tr("Open")
			bg, fg := p.SuccessSurface, p.Success
			if detail.State == "closed" {
				lbl = s.tr("Closed")
				bg, fg = p.AccentSurface, p.Accent
			}
			ui.Text(c, lbl).FontSize(10).FontWeight(630).TextColor(fg).Padding(1.5, 7).Radius(999).Background(bg).SingleLine()
		}
		ui.Spacer(c)
		if detail != nil && detail.URL != "" {
			toolbarIconBtn(c, p, "issue-open-url", s.tr("Open on GitHub"), "", kubai.ExternalLink(), false, false).
				OnClick(func() { s.openFolderInOS(detail.URL) })
		}
		toolbarIconBtn(c, p, "issue-detail-refresh", s.tr("Refresh"), "", kubai.RefreshCw(), false, pv.gh.issueDetailLoading).
			OnClick(func() { s.loadGitHubIssueDetail(t.ID, num, false) })
	})

	if detail == nil || detail.Number != num {
		if pv.gh.issueDetailLoading {
			ui.Column(c).Grow(1).FillWidth().Center().Padding(24).Gap(8).Children(func() {
				ui.Icon(c, kubai.LoaderCircle()).FontSize(20).TextColor(p.Accent)
				ui.Text(c, s.tr("Loading…")).FontSize(12).TextColor(p.TextSubtle)
			})
			return
		}
		display.Empty(c, display.EmptyProps{
			Icon:  kubai.CircleAlert(),
			Title: fmt.Sprintf("Issue #%d", num),
		})
		return
	}

	ui.Scroll(c.Key(fmt.Sprintf("issue-detail-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).Padding(10, 12, 18, 12).Children(func() {
		ui.Column(c).FillWidth().Gap(10).Children(func() {
			// Title & meta
			ui.Column(c).FillWidth().Gap(5).Children(func() {
				ui.Text(c, detail.Title).FontSize(14).FontWeight(650).TextColor(p.Text).LineHeight(1.35).Selectable()
				ui.Row(c).Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
					ui.Text(c, "@"+detail.Author).FontSize(11).FontWeight(560).TextColor(p.TextMuted)
					if rel := ghRelativeTime(detail.CreatedAt, s.isZH()); rel != "" {
						ui.Text(c, "· "+rel).FontSize(11).TextColor(p.TextSubtle)
					}
					if detail.Milestone != "" {
						ui.Text(c, detail.Milestone).FontSize(10).TextColor(p.Accent).Padding(1, 6).Radius(999).Background(p.AccentSurface)
					}
					for _, lb := range detail.Labels {
						ui.Text(c, lb).FontSize(10).TextColor(p.TextMuted).Padding(1, 6).Radius(999).Background(p.Surface).Border(1, p.BorderSubtle)
					}
				})
			})

			// Primary action bar: Work on Issue (Agent) + Close/Reopen
			ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Children(func() {
				lobeBtn(c, p, "issue-work-agent", s.tr("Work on Issue"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Sparkles(),
				}).OnClick(func() {
					prompt := buildIssueWorkPrompt(*detail)
					s.dispatchPromptToSession(t.ID, prompt, fmt.Sprintf("已将 Issue #%d 派发给当前会话 Agent 处理", detail.Number))
				})
				ui.Spacer(c)
				if detail.State == "closed" {
					lobeBtn(c, p, "issue-reopen", s.tr("Reopen Issue"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Loading: pv.gh.issueActionBusy,
					}).OnClick(func() { s.setGitHubIssueState(t.ID, pv, detail.Number, "reopen") })
				} else {
					lobeBtn(c, p, "issue-close", s.tr("Close Issue"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Danger:  true,
						Loading: pv.gh.issueActionBusy,
					}).OnClick(func() {
						s.ask(fmt.Sprintf("%s #%d?", s.tr("Close Issue"), detail.Number), func() {
							s.setGitHubIssueState(t.ID, pv, detail.Number, "close")
						})
					})
				}
			})

			// Issue Body (Markdown)
			ui.Column(c).FillWidth().Padding(11, 12).Radius(10).Gap(6).
				Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
				if strings.TrimSpace(detail.Body) == "" {
					ui.Text(c, s.tr("No description provided.")).FontSize(12).TextColor(p.TextSubtle)
				} else {
					s.chatMarkdown(c, t, fmt.Sprintf("issue-body-md-%d", detail.Number), detail.Body, lmarkdown.MarkdownProps{
						Variant:    lmarkdown.Default,
						FontSize:   12.5,
						LineHeight: 1.58,
					})
				}
			})

			// Issue Comments
			ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(2, 2, 0, 2).Children(func() {
				ui.Icon(c, kubai.MessageSquare()).FontSize(12.5).TextColor(p.Accent)
				ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Discussion"), len(detail.Comments))).
					FontSize(11.5).FontWeight(630).TextColor(p.TextMuted)
			})
			if len(detail.Comments) == 0 {
				ui.Text(c, s.tr("No comments yet")).FontSize(12).TextColor(p.TextSubtle).Padding(0, 4)
			}
			for ci, cmItem := range detail.Comments {
				cm := cmItem
				ui.Column(c.Key(fmt.Sprintf("issue-cm-%d-%d", detail.Number, ci))).
					FillWidth().Padding(9, 11).Radius(10).Gap(5).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						ui.Text(c, "@"+cm.Author).FontSize(11.5).FontWeight(620).TextColor(p.Text).SingleLine()
						ui.Spacer(c)
						ui.Text(c, ghRelativeTime(cm.CreatedAt, s.isZH())).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					})
					s.chatMarkdown(c, t, fmt.Sprintf("issue-cm-md-%d-%d", detail.Number, ci), cm.Body, lmarkdown.MarkdownProps{
						Variant:    lmarkdown.Default,
						FontSize:   12,
						LineHeight: 1.56,
					})
				})
			}

			// Inline Issue Comment Composer with Markdown Preview
			ui.Column(c.Key("issue-composer")).FillWidth().Padding(10, 11).Radius(10).Gap(7).
				Background(p.Canvas.Alpha(0.75)).Border(1, p.Border).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
					ui.Text(c, s.tr("Comment")).FontSize(11.5).FontWeight(600).TextColor(p.TextMuted)
					ui.Spacer(c)
					prevToggle := ui.ButtonBase(c.Key("issue-compose-prev")).Label(s.tr("Preview")).
						Height(22).Padding(0, 6).Gap(3).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if pv.gh.issueCommentPreview {
						prevToggle.Background(p.AccentSurface)
					} else if prevToggle.Hovered() {
						prevToggle.Background(p.SurfaceHover)
					}
					prevToggle.Children(func() {
						ic := kubai.Eye()
						lbl := s.tr("Preview")
						if pv.gh.issueCommentPreview {
							ic = kubai.Code()
							lbl = s.tr("Edit")
						}
						ui.Icon(c, ic).FontSize(11).TextColor(p.TextMuted)
						ui.Text(c, lbl).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() { pv.gh.issueCommentPreview = !pv.gh.issueCommentPreview })
				})
				if pv.gh.issueCommentPreview {
					ui.Box(c).FillWidth().MinHeight(64).Padding(8, 10).Radius(8).Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						if strings.TrimSpace(pv.gh.issueCommentDraft) == "" {
							ui.Text(c, s.tr("Empty Markdown document")).FontSize(11.5).TextColor(p.TextSubtle)
						} else {
							s.chatMarkdown(c, t, fmt.Sprintf("issue-draft-prev-%d", detail.Number), pv.gh.issueCommentDraft, lmarkdown.MarkdownProps{
								Variant:    lmarkdown.Default,
								FontSize:   12,
								LineHeight: 1.56,
							})
						}
					})
				} else {
					field.TextArea(c.Key("issue-comment-ta"), &pv.gh.issueCommentDraft, field.TextAreaProps{
						Placeholder: s.tr("Write a comment or review in Markdown…"),
						MinRows:     3,
					})
				}
				ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
					lobeBtn(c, p, "issue-comment-submit", s.tr("Comment"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.SendHorizontal(),
						Disabled: strings.TrimSpace(pv.gh.issueCommentDraft) == "" || pv.gh.issueCommentSending,
						Loading:  pv.gh.issueCommentSending,
					}).OnClick(func() { s.submitIssueComment(t.ID, pv, detail.Number) })
				})
			})
		})
	})
}

// --- Shared Small Badge Renderers ---

func prStateColor(p palette, state string, draft bool) ui.Color {
	if draft {
		return p.TextSubtle
	}
	switch strings.ToUpper(state) {
	case "MERGED":
		return p.Accent
	case "CLOSED":
		return p.Danger
	default:
		return p.Success
	}
}

func (s *desktop) renderPRStateBadge(c *ui.Context, p palette, state string, draft bool) {
	lbl := s.tr("Open")
	bg, fg := p.SuccessSurface, p.Success
	switch {
	case strings.EqualFold(state, "MERGED"):
		lbl, bg, fg = s.tr("Merged"), p.AccentSurface, p.Accent
	case strings.EqualFold(state, "CLOSED"):
		lbl, bg, fg = s.tr("Closed"), p.DangerSurface, p.Danger
	case draft:
		lbl, bg, fg = s.tr("Draft"), p.Surface, p.TextMuted
	}
	ui.Text(c, lbl).FontSize(10).FontWeight(630).TextColor(fg).
		Padding(1.5, 7).Radius(999).Background(bg).SingleLine().Shrink(0)
}

func (s *desktop) renderReviewDecisionChip(c *ui.Context, p palette, decision string) {
	var lbl string
	var bg, fg ui.Color
	switch strings.ToUpper(decision) {
	case "APPROVED":
		lbl, bg, fg = s.tr("Approved"), p.SuccessSurface, p.Success
	case "CHANGES_REQUESTED":
		lbl, bg, fg = s.tr("Changes requested"), p.DangerSurface, p.Danger
	case "REVIEW_REQUIRED":
		lbl, bg, fg = s.tr("Review required"), p.WarningSurface, p.Warning
	case "COMMENTED":
		lbl, bg, fg = s.tr("Comment"), p.Surface, p.TextMuted
	default:
		return
	}
	ui.Text(c, lbl).FontSize(9.5).FontWeight(620).TextColor(fg).
		Padding(1, 6).Radius(999).Background(bg).SingleLine().Shrink(0)
}

func (s *desktop) renderPRCheckSummaryPill(c *ui.Context, p palette, pr app.GitHubPRSummary) {
	total := pr.CheckPassCount + pr.CheckFailCount + pr.CheckPendingCount
	if total == 0 {
		return
	}
	var icon *ui.SVG
	var bg, fg ui.Color
	var txt string
	switch pr.CheckSummary {
	case "fail":
		icon, bg, fg = kubai.CircleAlert(), p.DangerSurface, p.Danger
		txt = fmt.Sprintf("%d/%d", pr.CheckFailCount, total)
	case "pending":
		icon, bg, fg = kubai.Clock(), p.WarningSurface, p.Warning
		txt = fmt.Sprintf("%d/%d", pr.CheckPassCount, total)
	default:
		icon, bg, fg = kubai.CircleCheck(), p.SuccessSurface, p.Success
		txt = fmt.Sprintf("%d/%d", pr.CheckPassCount, total)
	}
	ui.Row(c).Gap(3).Padding(1, 5).Radius(999).AlignItems(ui.Center).Background(bg).Shrink(0).Children(func() {
		ui.Icon(c, icon).FontSize(10).TextColor(fg)
		ui.Text(c, txt).Font(p.CodeFont).FontFeatures("tnum").FontSize(9.5).FontWeight(640).TextColor(fg).SingleLine()
	})
}
