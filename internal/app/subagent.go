package app

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

const (
	maxSubagentsPerRun          = 12
	maxConcurrentSubagents      = 6
	maxSubagentHistoryPerThread = 64
	subagentMaxWaitChunk        = 25 * time.Second
	subagentDefaultSyncWait     = 600 * time.Second
	subagentMaxSyncWait         = 1800 * time.Second
	subagentMaxOutputBytes      = 96 << 10
	subagentMaxChildSteps       = 60
	subagentFlushInterval       = 250 * time.Millisecond
	subagentTimelineJSONBudget  = 54 * 1024
)

// AgentModelSummary describes a single selectable model advertised by a runtime.
type AgentModelSummary struct {
	ID                 string                     `json:"id"`
	Name               string                     `json:"name,omitempty"`
	Aliases            []string                   `json:"aliases,omitempty"`
	IsDefault          bool                       `json:"is_default,omitempty"`
	Efforts            []domain.EffortLevel       `json:"efforts,omitempty"`
	DefaultEffort      domain.EffortLevel         `json:"default_effort,omitempty"`
	ServiceTiers       []domain.ServiceTierOption `json:"service_tiers,omitempty"`
	DefaultServiceTier domain.ServiceTier         `json:"default_service_tier,omitempty"`
}

// AgentCatalogEntry describes an available agent runtime and its known models/efforts.
type AgentCatalogEntry struct {
	ID               string               `json:"id"`
	Name             string               `json:"name"`
	Available        bool                 `json:"available"`
	DefaultModel     string               `json:"default_model,omitempty"`
	DefaultEffort    domain.EffortLevel   `json:"default_effort,omitempty"`
	SupportedEfforts []domain.EffortLevel `json:"supported_efforts,omitempty"`
	Models           []AgentModelSummary  `json:"models,omitempty"`
}

// ListAgentsResult is returned by tool.list_agents.
type ListAgentsResult struct {
	ParentRuntime string              `json:"parent_runtime,omitempty"`
	ParentModel   string              `json:"parent_model,omitempty"`
	Agents        []AgentCatalogEntry `json:"agents"`
}

// SubagentStep summarizes one tool invocation performed by a delegated subagent.
type SubagentStep struct {
	Tool   string `json:"tool"`
	Target string `json:"target,omitempty"`
	Status string `json:"status,omitempty"`
}

// SubagentResult describes the current or terminal state and output of a delegated subagent.
type SubagentResult struct {
	SubagentID        string         `json:"subagent_id"`
	Status            string         `json:"status"` // "running", "completed", "failed", "cancelled", "interrupted"
	Agent             string         `json:"agent"`
	AgentName         string         `json:"agent_name,omitempty"`
	RequestedModel    string         `json:"requested_model,omitempty"`
	Model             string         `json:"model,omitempty"`
	ModelName         string         `json:"model_name,omitempty"`
	RequestedEffort   string         `json:"requested_effort,omitempty"`
	Effort            string         `json:"effort,omitempty"`
	ServiceTier       string         `json:"service_tier,omitempty"`
	ReadOnly          bool           `json:"read_only"`
	Title             string         `json:"title,omitempty"`
	Workdir           string         `json:"workdir,omitempty"`
	ProviderSessionID string         `json:"provider_session_id,omitempty"`
	Output            string         `json:"output,omitempty"`
	Detail            string         `json:"detail,omitempty"`
	Warnings          []string       `json:"warnings,omitempty"`
	StepsCount        int            `json:"steps_count"`
	RecentSteps       []SubagentStep `json:"recent_steps,omitempty"`
	StartedAt         time.Time      `json:"started_at"`
	EndedAt           *time.Time     `json:"ended_at,omitempty"`
	DurationMs        int64          `json:"duration_ms"`
}

// SubagentWaitResult is returned by tool.subagent_wait.
type SubagentWaitResult struct {
	Done     bool             `json:"done"`
	TimedOut bool             `json:"timed_out,omitempty"`
	Results  []SubagentResult `json:"results"`
}

// SubagentListResult is returned by tool.subagent_status when listing all subagents for a thread.
type SubagentListResult struct {
	Subagents []SubagentResult `json:"subagents"`
}

type subagentExec struct {
	turn     int
	done     chan struct{}
	cancel   context.CancelFunc
	controls chan agent.Control

	mu       sync.Mutex
	terminal *SubagentResult
}

func (e *subagentExec) setTerminal(res SubagentResult) {
	if e == nil {
		return
	}
	e.mu.Lock()
	cp := res
	if res.EndedAt != nil {
		t := *res.EndedAt
		cp.EndedAt = &t
	}
	cp.Warnings = append([]string(nil), res.Warnings...)
	cp.RecentSteps = append([]SubagentStep(nil), res.RecentSteps...)
	e.terminal = &cp
	e.mu.Unlock()
}

func (e *subagentExec) getTerminal() (SubagentResult, bool) {
	if e == nil {
		return SubagentResult{}, false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.terminal == nil {
		return SubagentResult{}, false
	}
	cp := *e.terminal
	if e.terminal.EndedAt != nil {
		t := *e.terminal.EndedAt
		cp.EndedAt = &t
	}
	cp.Warnings = append([]string(nil), e.terminal.Warnings...)
	cp.RecentSteps = append([]SubagentStep(nil), e.terminal.RecentSteps...)
	return cp, true
}

func isChanClosed(ch <-chan struct{}) bool {
	if ch == nil {
		return true
	}
	select {
	case <-ch:
		return true
	default:
		return false
	}
}

type activeParentRun struct {
	ctx  context.Context
	sink *streamSink
}

type managedSubagent struct {
	id             string
	entryID        string
	parentThreadID string
	parentRunID    string // guarded strictly by subagentManager.mu
	parentRuntime  string
	agentID        string
	agentName      string
	requestedModel string
	model          string
	modelName      string
	requestedEff   string
	effort         domain.EffortLevel
	serviceTier    domain.ServiceTier
	readOnly       bool
	title          string
	prompt         string
	timelinePrompt string
	workdir        string
	background     bool
	collab         *sessionCollabState

	mu                sync.Mutex
	status            string
	providerSessionID string
	boundModel        string
	turnCount         int
	priorTranscript   string
	outputOrder       []string
	outputByID        map[string]string
	totalOutputBytes  int
	outputTruncated   bool
	steps             []SubagentStep
	stepKeys          []string
	stepIdx           map[string]int
	stepCount         int
	detail            string
	warnings          []string
	startedAt         time.Time
	endedAt           time.Time
	lastFlush         time.Time
	curExec           *subagentExec
	parentSink        *streamSink
}

type subagentManager struct {
	mu          sync.Mutex
	byID        map[string]*managedSubagent
	byThread    map[string][]string
	byRun       map[string]map[string]*managedSubagent
	runReserved map[string]int
	runClosed   map[string]bool
	runs        map[string]*activeParentRun
	hintSent    map[string]bool
	sem         chan struct{}
}

func newSubagentManager() *subagentManager {
	return &subagentManager{
		byID:        make(map[string]*managedSubagent),
		byThread:    make(map[string][]string),
		byRun:       make(map[string]map[string]*managedSubagent),
		runReserved: make(map[string]int),
		runClosed:   make(map[string]bool),
		runs:        make(map[string]*activeParentRun),
		hintSent:    make(map[string]bool),
		sem:         make(chan struct{}, maxConcurrentSubagents),
	}
}

func (m *subagentManager) registerRun(runID string, runCtx context.Context, sink *streamSink) {
	if m == nil || runID == "" {
		return
	}
	m.mu.Lock()
	m.runs[runID] = &activeParentRun{ctx: runCtx, sink: sink}
	delete(m.runClosed, runID)
	delete(m.runReserved, runID)
	m.mu.Unlock()
}

func (m *subagentManager) closeRun(runID string) {
	if m == nil || runID == "" {
		return
	}
	m.mu.Lock()
	m.runClosed[runID] = true
	m.mu.Unlock()
}

func (m *subagentManager) cleanupRun(runID string) {
	if m == nil || runID == "" {
		return
	}
	m.closeRun(runID)
	m.cancelRun(runID, 2*time.Second)
	m.unregisterRun(runID)
}

func (m *subagentManager) unregisterRun(runID string) {
	if m == nil || runID == "" {
		return
	}
	m.mu.Lock()
	ar := m.runs[runID]
	delete(m.runs, runID)
	delete(m.runClosed, runID)
	delete(m.runReserved, runID)
	var subs []*managedSubagent
	for _, sub := range m.byRun[runID] {
		subs = append(subs, sub)
	}
	delete(m.byRun, runID)
	m.mu.Unlock()

	var targetSink *streamSink
	if ar != nil {
		targetSink = ar.sink
	}
	for _, sub := range subs {
		sub.mu.Lock()
		if targetSink == nil || sub.parentSink == targetSink {
			sub.parentSink = nil
		}
		sub.mu.Unlock()
	}
}

func (m *subagentManager) getRun(runID string) (context.Context, *streamSink, bool) {
	if m == nil || runID == "" {
		return nil, nil, false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	ar := m.runs[runID]
	if ar == nil || m.runClosed[runID] {
		return nil, nil, false
	}
	return ar.ctx, ar.sink, true
}

func (m *subagentManager) reserveRunSlot(runID string) (context.Context, *streamSink, error) {
	if m == nil || runID == "" {
		return nil, nil, domain.ErrConflict
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	ar := m.runs[runID]
	if ar == nil || m.runClosed[runID] {
		return nil, nil, domain.ErrConflict
	}
	if len(m.byRun[runID])+m.runReserved[runID] >= maxSubagentsPerRun {
		return nil, nil, fmt.Errorf("%w: maximum %d subagents per turn reached", domain.ErrConflict, maxSubagentsPerRun)
	}
	m.runReserved[runID]++
	return ar.ctx, ar.sink, nil
}

func (m *subagentManager) releaseRunSlot(runID string) {
	if m == nil || runID == "" {
		return
	}
	m.mu.Lock()
	if m.runReserved[runID] > 0 {
		m.runReserved[runID]--
	}
	m.mu.Unlock()
}

func (m *subagentManager) markHintSent(key string) bool {
	if m == nil || key == "" {
		return true
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.hintSent[key] {
		return true
	}
	m.hintSent[key] = true
	return false
}

// cancelRun cancels any active subagents belonging to runID and waits up to
// waitTimeout so their terminal timeline entries flush before streamSink drains.
func (m *subagentManager) cancelRun(runID string, waitTimeout time.Duration) {
	if m == nil || runID == "" {
		return
	}
	m.mu.Lock()
	targets := make([]*managedSubagent, 0, len(m.byRun[runID]))
	for _, sub := range m.byRun[runID] {
		targets = append(targets, sub)
	}
	m.mu.Unlock()

	var waitChans []chan struct{}
	for _, sub := range targets {
		sub.mu.Lock()
		exec := sub.curExec
		sub.mu.Unlock()
		if exec == nil || isChanClosed(exec.done) {
			continue
		}
		if exec.controls != nil {
			offer(exec.controls, agent.Control{Kind: "cancel"})
		}
		if exec.cancel != nil {
			exec.cancel()
		}
		waitChans = append(waitChans, exec.done)
	}
	if len(waitChans) == 0 || waitTimeout <= 0 {
		return
	}
	timer := time.NewTimer(waitTimeout)
	defer timer.Stop()
	for _, ch := range waitChans {
		select {
		case <-ch:
		case <-timer.C:
			return
		}
	}
}

func (m *subagentManager) commitSubagent(runID string, sub *managedSubagent) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.runReserved[runID] > 0 {
		m.runReserved[runID]--
	}
	sub.parentRunID = runID
	m.byID[sub.id] = sub
	if m.byRun[runID] == nil {
		m.byRun[runID] = make(map[string]*managedSubagent, 4)
	}
	m.byRun[runID][sub.id] = sub

	list := append(m.byThread[sub.parentThreadID], sub.id)
	if len(list) > maxSubagentHistoryPerThread {
		kept := make([]string, 0, len(list))
		overflow := len(list) - maxSubagentHistoryPerThread
		for _, id := range list {
			if overflow > 0 {
				if existing := m.byID[id]; existing != nil {
					existing.mu.Lock()
					isDone := existing.status != "running" && isChanClosed(execDoneChanLocked(existing.curExec))
					existing.mu.Unlock()
					if isDone {
						delete(m.byID, id)
						if existing.parentRunID != "" && m.byRun[existing.parentRunID] != nil {
							delete(m.byRun[existing.parentRunID], id)
							if len(m.byRun[existing.parentRunID]) == 0 {
								delete(m.byRun, existing.parentRunID)
							}
						}
						overflow--
						continue
					}
				}
			}
			kept = append(kept, id)
		}
		list = kept
	}
	m.byThread[sub.parentThreadID] = list
}

func execDoneChanLocked(exec *subagentExec) chan struct{} {
	if exec == nil {
		return nil
	}
	return exec.done
}

func (m *subagentManager) reparentForFollowup(newRunID string, sub *managedSubagent, nextTurnExec *subagentExec, prepare func(parentSink *streamSink) error) error {
	if m == nil || newRunID == "" || sub == nil || nextTurnExec == nil {
		return domain.ErrConflict
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	ar := m.runs[newRunID]
	if ar == nil || m.runClosed[newRunID] {
		return domain.ErrConflict
	}
	sub.mu.Lock()
	defer sub.mu.Unlock()
	if sub.status == "running" {
		return fmt.Errorf("%w: subagent %q is still running", domain.ErrConflict, sub.id)
	}
	if err := prepare(ar.sink); err != nil {
		return err
	}
	oldRunID := sub.parentRunID
	if oldRunID != "" && oldRunID != newRunID && m.byRun[oldRunID] != nil {
		delete(m.byRun[oldRunID], sub.id)
		if len(m.byRun[oldRunID]) == 0 {
			delete(m.byRun, oldRunID)
		}
	}
	sub.parentRunID = newRunID
	if m.byRun[newRunID] == nil {
		m.byRun[newRunID] = make(map[string]*managedSubagent, 4)
	}
	m.byRun[newRunID][sub.id] = sub
	sub.curExec = nextTurnExec
	return nil
}

func (m *subagentManager) listForRun(runID string) []SubagentResult {
	if m == nil || runID == "" {
		return nil
	}
	m.mu.Lock()
	subs := make([]*managedSubagent, 0, len(m.byRun[runID]))
	for _, sub := range m.byRun[runID] {
		subs = append(subs, sub)
	}
	m.mu.Unlock()
	out := make([]SubagentResult, 0, len(subs))
	for _, sub := range subs {
		out = append(out, sub.snapshot())
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].StartedAt.Equal(out[j].StartedAt) {
			return out[i].StartedAt.Before(out[j].StartedAt)
		}
		return out[i].SubagentID < out[j].SubagentID
	})
	return out
}

func (m *subagentManager) lookupForThread(subagentID, threadID string) (*managedSubagent, bool) {
	id := strings.TrimSpace(subagentID)
	if m == nil || id == "" {
		return nil, false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	sub := m.byID[id]
	if sub == nil || sub.parentThreadID != threadID {
		return nil, false
	}
	return sub, true
}

func (m *subagentManager) listForThread(threadID string) []*managedSubagent {
	if m == nil || threadID == "" {
		return nil
	}
	m.mu.Lock()
	ids := append([]string(nil), m.byThread[threadID]...)
	out := make([]*managedSubagent, 0, len(ids))
	for _, id := range ids {
		if sub := m.byID[id]; sub != nil {
			out = append(out, sub)
		}
	}
	m.mu.Unlock()
	return out
}

func resolveSubagentRuntime(raw string) string {
	norm := strings.ToLower(strings.TrimSpace(raw))
	switch norm {
	case "codex", "openai", "chatgpt":
		return "codex"
	case "claude", "claude code", "claudecode", "claude-code", "anthropic":
		return "claude"
	case "agy", "antigravity", "gemini":
		return "agy"
	case "pi", "pi-coding-agent", "pi coding agent":
		return "pi"
	case "dim", "dimcode", "dimagent", "dima":
		return "dim"
	default:
		if domain.IsKnownRuntime(norm) {
			return norm
		}
		return ""
	}
}

func (a *App) ensureRuntimeCatalog(ctx context.Context, rt string, refresh bool) (agent.Info, domain.RuntimeSettings) {
	settings := a.runtimeSettings()
	cached := a.cachedRuntimes(settings, rt)
	info, ok := cached[rt]
	if !refresh && ok && len(info.Models) > 0 {
		return info, settings
	}
	ad := a.adapters[rt]
	if ad == nil {
		return info, settings
	}
	probeCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	probed := a.probeOne(probeCtx, rt, ad, settings.ConfigFor(rt), refresh)
	if refreshed := a.cachedRuntimes(settings, rt); len(refreshed[rt].Models) > 0 || refreshed[rt].Available {
		return refreshed[rt], settings
	}
	home, _ := os.UserHomeDir()
	return enrichRuntimeCatalog(rt, probed, settings, a.cachedNativeCodexModels(), home, a.dataDir), settings
}

func splitModelTokens(raw string) []string {
	var tokens []string
	var cur strings.Builder
	curKind := 0 // 0=none, 1=alpha, 2=digit
	flush := func() {
		if cur.Len() > 0 {
			tokens = append(tokens, cur.String())
			cur.Reset()
		}
		curKind = 0
	}
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		switch {
		case unicode.IsLetter(r):
			if curKind != 1 {
				flush()
				curKind = 1
			}
			cur.WriteRune(r)
		case unicode.IsDigit(r):
			if curKind != 2 {
				flush()
				curKind = 2
			}
			cur.WriteRune(r)
		default:
			flush()
		}
	}
	flush()
	return tokens
}

func compactAlphaNum(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func tokensContainMultiset(candTokens, queryTokens []string) (allMatched bool, ordered bool) {
	if len(queryTokens) == 0 {
		return false, false
	}
	used := make([]bool, len(candTokens))
	lastPos := -1
	ordered = true
	for _, qt := range queryTokens {
		found := false
		for i, ct := range candTokens {
			if !used[i] && ct == qt {
				used[i] = true
				if i <= lastPos {
					ordered = false
				}
				lastPos = i
				found = true
				break
			}
		}
		if !found {
			return false, false
		}
	}
	return true, ordered
}

func hasContiguousSubsequence(candTokens, queryTokens []string) bool {
	if len(queryTokens) == 0 || len(candTokens) < len(queryTokens) {
		return false
	}
	for i := 0; i <= len(candTokens)-len(queryTokens); i++ {
		match := true
		for j := range queryTokens {
			if candTokens[i+j] != queryTokens[j] {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

func matchModelFromCatalog(models []domain.ModelInfo, rawModel string) (domain.ModelInfo, bool) {
	q := strings.TrimSpace(rawModel)
	if q == "" || len(models) == 0 {
		return domain.ModelInfo{}, false
	}
	// 1. Exact ID / ResolvedID / Aliases / Name match (case-insensitive).
	for _, m := range models {
		if m.MatchesID(q) {
			return m, true
		}
	}
	// 2. Normalized compact alphanumeric match across ID / ResolvedID / Name / Aliases.
	qCompact := compactAlphaNum(q)
	if qCompact != "" {
		for _, m := range models {
			candidates := append([]string{m.ID, m.ResolvedID, m.Name}, m.Aliases...)
			for _, cand := range candidates {
				if cand != "" && compactAlphaNum(cand) == qCompact {
					return m, true
				}
			}
		}
	}

	// 3. Token-set matching (e.g. "Astra 6.2" -> ["astra","6","2"] matches "gpt-6.2-astra" ["gpt","6","2","astra"]).
	qTokens := splitModelTokens(q)
	if len(qTokens) > 0 {
		type candidateScore struct {
			model domain.ModelInfo
			score int
			idLen int
		}
		var best *candidateScore
		for _, m := range models {
			fields := append([]string{m.ID, m.Name, m.ResolvedID}, m.Aliases...)
			maxFieldScore := 0
			for _, f := range fields {
				if strings.TrimSpace(f) == "" {
					continue
				}
				cTokens := splitModelTokens(f)
				ok, ordered := tokensContainMultiset(cTokens, qTokens)
				if !ok {
					continue
				}
				sc := 1000
				if ordered {
					sc += 200
				}
				if hasContiguousSubsequence(cTokens, qTokens) {
					sc += 300
				}
				// Prefer tighter token coverage (fewer extra tokens).
				extra := max(0, len(cTokens)-len(qTokens))
				sc -= extra * 25
				if m.IsDefault {
					sc += 20
				}
				if strings.EqualFold(f, m.Name) || strings.EqualFold(f, m.ID) {
					sc += 10
				}
				if sc > maxFieldScore {
					maxFieldScore = sc
				}
			}
			if maxFieldScore > 0 {
				if best == nil || maxFieldScore > best.score || (maxFieldScore == best.score && len(m.ID) < best.idLen) {
					cp := m
					best = &candidateScore{model: cp, score: maxFieldScore, idLen: len(m.ID)}
				}
			}
		}
		if best != nil {
			return best.model, true
		}
	}

	// 4. Unambiguous compact substring fallback.
	if len(qCompact) >= 3 {
		var matches []domain.ModelInfo
		for _, m := range models {
			candidates := append([]string{m.ID, m.Name, m.ResolvedID}, m.Aliases...)
			matched := false
			for _, cand := range candidates {
				if cc := compactAlphaNum(cand); cc != "" && strings.Contains(cc, qCompact) {
					matched = true
					break
				}
			}
			if matched {
				matches = append(matches, m)
			}
		}
		if len(matches) == 1 {
			return matches[0], true
		}
	}
	return domain.ModelInfo{}, false
}

func (a *App) resolveSubagentModel(ctx context.Context, rt, rawModel string) (modelID, modelName string, matched *domain.ModelInfo, warning string, err error) {
	info, settings := a.ensureRuntimeCatalog(ctx, rt, false)
	rtCfg := settings.ConfigFor(rt)
	models := info.Models
	q := strings.TrimSpace(rawModel)
	if q == "" {
		if cfgModel := strings.TrimSpace(rtCfg.Model); cfgModel != "" {
			if m, ok := matchModelFromCatalog(models, cfgModel); ok {
				cp := m
				return m.ID, firstNonEmpty(m.Name, m.ID), &cp, "", nil
			}
			return cfgModel, cfgModel, nil, "", nil
		}
		if def, ok := domain.DefaultModel(models); ok {
			cp := def
			return def.ID, firstNonEmpty(def.Name, def.ID), &cp, "", nil
		}
		return "", "", nil, "", nil
	}

	if m, ok := matchModelFromCatalog(models, q); ok {
		cp := m
		return m.ID, firstNonEmpty(m.Name, m.ID), &cp, "", nil
	}
	if len(models) == 0 {
		return q, q, nil, "", nil
	}
	// If q looks like a slug/ID (no spaces), pass it through with a warning so custom/newly released models still work.
	if !strings.ContainsAny(q, " \t\r\n") {
		return q, q, nil, fmt.Sprintf("model %q was not found in %s's cached catalog; passing it directly to %s", q, rt, runtimeDisplayName(rt)), nil
	}
	sample := make([]string, 0, min(6, len(models)))
	for i := 0; i < len(models) && i < 6; i++ {
		if models[i].Name != "" && !strings.EqualFold(models[i].Name, models[i].ID) {
			sample = append(sample, fmt.Sprintf("%s (%s)", models[i].Name, models[i].ID))
		} else {
			sample = append(sample, models[i].ID)
		}
	}
	return "", "", nil, "", fmt.Errorf("%w: model %q not found for %s; available models include: %s (call list_agents to inspect all)",
		domain.ErrInvalid, q, runtimeDisplayName(rt), strings.Join(sample, ", "))
}

var subagentEffortLadder = []domain.EffortLevel{
	domain.EffortLow,
	domain.EffortMedium,
	domain.EffortHigh,
	domain.EffortXHigh,
	domain.EffortMax,
	domain.EffortUltra,
}

func normalizeSubagentEffortInput(raw string) (domain.EffortLevel, bool) {
	s := strings.ToLower(strings.TrimSpace(raw))
	switch s {
	case "", "default", "auto", "inherit", "默认":
		return domain.EffortDefault, true
	case "low", "minimal", "min", "fast", "light", "低", "浅", "轻量":
		return domain.EffortLow, true
	case "medium", "med", "mid", "normal", "balanced", "standard", "中", "中等", "标准":
		return domain.EffortMedium, true
	case "high", "deep", "strong", "高", "深", "深度":
		return domain.EffortHigh, true
	case "xhigh", "x-high", "x_high", "extra_high", "extra-high", "extra high", "very_high", "very-high", "very high", "超高", "极高":
		return domain.EffortXHigh, true
	case "max", "maximum", "最大", "最高":
		return domain.EffortMax, true
	case "ultra", "ultrathink", "ultimate", "极致":
		return domain.EffortUltra, true
	default:
		return domain.EffortDefault, false
	}
}

func resolveSubagentEffort(raw string, matched *domain.ModelInfo, rtCfg domain.RuntimeConfig) (requested, effective domain.EffortLevel, warning string, err error) {
	parsed, ok := normalizeSubagentEffortInput(raw)
	if !ok {
		return "", "", "", fmt.Errorf("%w: unsupported effort %q (valid: low, medium, high, xhigh, max, ultra)", domain.ErrInvalid, raw)
	}
	requested = parsed
	effective = domain.EffectiveEffort(parsed, rtCfg.Effort)
	if effective != domain.EffortDefault && matched != nil && len(matched.Efforts) > 0 && !matched.SupportsEffort(effective) {
		idx := -1
		for i, lvl := range subagentEffortLadder {
			if lvl == effective {
				idx = i
				break
			}
		}
		var clamped domain.EffortLevel
		if idx >= 0 {
			for i := idx - 1; i >= 0; i-- {
				if matched.SupportsEffort(subagentEffortLadder[i]) {
					clamped = subagentEffortLadder[i]
					break
				}
			}
			if clamped == "" {
				for i := idx + 1; i < len(subagentEffortLadder); i++ {
					if matched.SupportsEffort(subagentEffortLadder[i]) {
						clamped = subagentEffortLadder[i]
						break
					}
				}
			}
		}
		if clamped != "" {
			warning = fmt.Sprintf("model %s does not support effort %s; clamped to %s", matched.ID, effective, clamped)
			effective = clamped
		}
	}
	return requested, effective, warning, nil
}

func resolveSubagentMode(parentThread domain.Thread, parentCfg domain.RuntimeConfig, readOnly *bool, mode string) (isReadOnly bool, permMode domain.PermissionMode) {
	parentEffective := domain.EffectiveMode(parentThread.PermissionMode, parentCfg.Mode)
	if parentEffective == domain.ModeApprovalRequired {
		return true, domain.ModeApprovalRequired
	}
	wantRO := false
	if readOnly != nil {
		wantRO = *readOnly
	} else {
		switch strings.ToLower(strings.TrimSpace(mode)) {
		case "readonly", "read-only", "read_only", "review", "ro":
			wantRO = true
		}
	}
	return wantRO, parentEffective
}

func effectiveRunDelegations(r domain.Run) []domain.AgentMention {
	var out []domain.AgentMention
	out = append(out, r.Delegations...)
	if _, isPeer := domain.ParsePeerMessage(r.Input); !isPeer {
		out = append(out, domain.ParseAgentMentions(r.Input)...)
	}
	return out
}

func enforceStoredDelegationReadOnly(delegations []domain.AgentMention, rt, modelID string, requestedRO *bool) (forcedRO bool, warning string) {
	if len(delegations) == 0 {
		return false, ""
	}
	var byAgent []domain.AgentMention
	for _, d := range delegations {
		if domain.ResolveAgentMentionAlias(d.Agent) == rt {
			byAgent = append(byAgent, d)
		}
	}
	if len(byAgent) == 0 {
		return false, ""
	}
	if modelID != "" {
		qCompact := compactAlphaNum(modelID)
		var byModel []domain.AgentMention
		for _, d := range byAgent {
			if d.Model == "" {
				continue
			}
			if strings.EqualFold(d.Model, modelID) || (qCompact != "" && compactAlphaNum(d.Model) == qCompact) {
				byModel = append(byModel, d)
			}
		}
		if len(byModel) > 0 {
			byAgent = byModel
		}
	}
	hasExplicitRO := false
	for _, d := range byAgent {
		if d.ReadOnly == nil || !*d.ReadOnly {
			return false, ""
		}
		hasExplicitRO = true
	}
	if !hasExplicitRO {
		return false, ""
	}
	if requestedRO != nil && !*requestedRO {
		return true, "enforced read-only mode per user's @agent delegation configuration"
	}
	return true, ""
}

func resolveSubagentWorkdir(parentWorktree, rawWorkdir string) (string, error) {
	wt := strings.TrimSpace(parentWorktree)
	raw := strings.TrimSpace(rawWorkdir)
	target := wt
	if raw != "" {
		target = raw
		if !filepath.IsAbs(target) && wt != "" {
			target = filepath.Join(wt, target)
		}
	}
	if target == "" {
		return "", nil
	}
	target = filepath.Clean(target)
	st, err := os.Stat(target)
	if err != nil || !st.IsDir() {
		return "", fmt.Errorf("%w: workdir %q does not exist or is not a directory", domain.ErrInvalid, rawWorkdir)
	}
	resolvedTarget, rerr := filepath.EvalSymlinks(target)
	if rerr != nil {
		return "", fmt.Errorf("%w: workdir %q cannot be resolved: %v", domain.ErrInvalid, target, rerr)
	}
	canonTarget := platform.CanonicalPath(resolvedTarget)
	if wt != "" {
		resolvedWT, werr := filepath.EvalSymlinks(wt)
		if werr != nil {
			return "", fmt.Errorf("%w: parent workspace %q cannot be resolved: %v", domain.ErrInvalid, wt, werr)
		}
		canonWT := platform.CanonicalPath(resolvedWT)
		rel, err := filepath.Rel(canonWT, canonTarget)
		if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
			return "", fmt.Errorf("%w: workdir %q must be inside the parent workspace", domain.ErrInvalid, firstNonEmpty(rawWorkdir, target))
		}
	}
	return canonTarget, nil
}

func extractSubagentChildStep(u agent.Update) (SubagentStep, bool) {
	if u.Kind != "tool" {
		return SubagentStep{}, false
	}
	title := strings.TrimSpace(u.Title)
	if title == "" {
		return SubagentStep{}, false
	}
	step := SubagentStep{
		Tool:   title,
		Status: strings.TrimSpace(u.Status),
	}
	switch {
	case strings.HasPrefix(title, "Shell · "):
		step.Tool = "shell"
		step.Target = strings.TrimSpace(strings.TrimPrefix(title, "Shell · "))
	case title == "File changes":
		step.Tool = "edit_file"
		for _, line := range strings.Split(u.Text, "\n") {
			if s := strings.TrimSpace(line); s != "" {
				step.Target = s
				break
			}
		}
	case strings.HasPrefix(title, "Web search · "):
		step.Tool = "web_search"
		step.Target = strings.TrimSpace(strings.TrimPrefix(title, "Web search · "))
	case strings.HasPrefix(title, "Image · "):
		step.Tool = "read_file"
		step.Target = strings.TrimSpace(strings.TrimPrefix(title, "Image · "))
	default:
		trimmed := strings.TrimSpace(u.Text)
		if strings.HasPrefix(trimmed, "{") {
			dec := json.NewDecoder(strings.NewReader(trimmed))
			var obj map[string]any
			if dec.Decode(&obj) == nil && obj != nil {
				for _, k := range []string{
					"file_path", "filePath", "path", "targetFile", "target_file",
					"command", "cmd", "commandLine", "command_line",
					"pattern", "query", "url", "target", "name",
				} {
					if v, ok := obj[k].(string); ok && strings.TrimSpace(v) != "" {
						step.Target = strings.TrimSpace(v)
						break
					}
				}
			}
		}
		if step.Target == "" && trimmed != "" && !strings.HasPrefix(trimmed, "{") {
			for _, line := range strings.Split(trimmed, "\n") {
				if s := strings.TrimSpace(line); s != "" {
					step.Target = s
					break
				}
			}
		}
	}
	step.Target = truncateRunes(strings.Join(strings.Fields(step.Target), " "), 120)
	return step, true
}

func truncateUTF8Bytes(s string, maxBytes int, suffix string) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	cut := maxBytes - len(suffix)
	if cut <= 0 {
		cut = maxBytes
		suffix = ""
	}
	if cut > len(s) {
		cut = len(s)
	}
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	for cut > 0 && !utf8.ValidString(s[:cut]) {
		cut--
	}
	return s[:cut] + suffix
}

func (sub *managedSubagent) currentTurnOutputLocked() string {
	if len(sub.outputOrder) == 0 {
		return ""
	}
	parts := make([]string, 0, len(sub.outputOrder))
	for _, id := range sub.outputOrder {
		if txt := strings.TrimSpace(sub.outputByID[id]); txt != "" {
			parts = append(parts, txt)
		}
	}
	return strings.Join(parts, "\n\n")
}

func (sub *managedSubagent) combinedOutputLocked() string {
	cur := sub.currentTurnOutputLocked()
	if sub.priorTranscript == "" {
		return cur
	}
	if cur == "" {
		return sub.priorTranscript
	}
	return sub.priorTranscript + "\n\n" + cur
}

func (sub *managedSubagent) effectiveModelLocked() (modelID, modelName string) {
	if sub.boundModel != "" {
		if sub.model == "" || (!strings.EqualFold(sub.boundModel, sub.model) && !strings.HasPrefix(strings.ToLower(sub.boundModel), strings.ToLower(sub.model))) {
			return sub.boundModel, ""
		}
	}
	if sub.model != "" {
		return sub.model, sub.modelName
	}
	return sub.boundModel, sub.modelName
}

func (sub *managedSubagent) snapshotLocked() SubagentResult {
	out := truncateUTF8Bytes(sub.currentTurnOutputLocked(), subagentMaxOutputBytes, "\n\n… (output truncated)")
	end := sub.endedAt
	var endedPtr *time.Time
	if !end.IsZero() {
		ec := end
		endedPtr = &ec
	} else {
		end = time.Now().UTC()
	}
	dur := end.Sub(sub.startedAt).Milliseconds()
	if dur < 0 {
		dur = 0
	}
	recent := append([]SubagentStep(nil), sub.steps...)
	if len(recent) > 12 {
		recent = recent[len(recent)-12:]
	}
	effModel, effModelName := sub.effectiveModelLocked()
	return SubagentResult{
		SubagentID:        sub.id,
		Status:            sub.status,
		Agent:             sub.agentID,
		AgentName:         sub.agentName,
		RequestedModel:    sub.requestedModel,
		Model:             effModel,
		ModelName:         effModelName,
		RequestedEffort:   sub.requestedEff,
		Effort:            string(sub.effort),
		ServiceTier:       string(sub.serviceTier),
		ReadOnly:          sub.readOnly,
		Title:             sub.title,
		Workdir:           sub.workdir,
		ProviderSessionID: sub.providerSessionID,
		Output:            out,
		Detail:            sub.detail,
		Warnings:          append([]string(nil), sub.warnings...),
		StepsCount:        sub.stepCount,
		RecentSteps:       recent,
		StartedAt:         sub.startedAt,
		EndedAt:           endedPtr,
		DurationMs:        dur,
	}
}

func (sub *managedSubagent) snapshot() SubagentResult {
	sub.mu.Lock()
	defer sub.mu.Unlock()
	return sub.snapshotLocked()
}

func (sub *managedSubagent) buildTimelineEntryLocked() (status string, payload string) {
	status = "inProgress"
	switch sub.status {
	case "completed":
		status = "completed"
	case "failed":
		status = "failed"
	case "cancelled", "interrupted":
		status = "interrupted"
	}

	outText := sub.combinedOutputLocked()
	if outText == "" && (sub.status == "failed" || sub.status == "cancelled" || sub.status == "interrupted") && sub.detail != "" {
		outText = sub.detail
	}
	promptText := truncateUTF8Bytes(sub.timelinePrompt, 8*1024, "…")
	effModel, effModelName := sub.effectiveModelLocked()
	stepsCopy := append([]SubagentStep(nil), sub.steps...)

	marshalWithOutput := func(outStr string) string {
		doc := map[string]any{
			"subagentId":    sub.id,
			"executorAgent": sub.agentID,
			"model":         effModel,
			"effort":        string(sub.effort),
			"readOnly":      sub.readOnly,
			"title":         sub.title,
			"prompt":        promptText,
			"background":    sub.background,
			"_stepCount":    sub.stepCount,
		}
		if effModelName != "" {
			doc["modelName"] = effModelName
		}
		if outStr != "" {
			doc["output"] = outStr
		}
		if len(stepsCopy) > 0 {
			doc["_steps"] = stepsCopy
		}
		b, err := json.Marshal(doc)
		if err != nil {
			return "{}"
		}
		return string(b)
	}

	outText = truncateUTF8Bytes(outText, 40*1024, "\n\n… (truncated in timeline preview)")
	payload = marshalWithOutput(outText)
	if len(payload) > subagentTimelineJSONBudget {
		excess := len(payload) - subagentTimelineJSONBudget + 512
		budget := max(512, len(outText)-excess)
		outText = truncateUTF8Bytes(outText, budget, "\n\n… (truncated in timeline preview)")
		payload = marshalWithOutput(outText)
	}
	return status, payload
}

func (sub *managedSubagent) emitTimelineUpdate(force bool) {
	sub.mu.Lock()
	sink := sub.parentSink
	if sink == nil {
		sub.mu.Unlock()
		return
	}
	now := time.Now()
	if !force && sub.status == "running" && !sub.lastFlush.IsZero() && now.Sub(sub.lastFlush) < subagentFlushInterval {
		sub.mu.Unlock()
		return
	}
	sub.lastFlush = now
	status, text := sub.buildTimelineEntryLocked()
	entryID := sub.entryID
	sub.mu.Unlock()

	_ = sink.UpdateRaw(agent.Update{
		ID:     entryID,
		Kind:   "tool",
		Title:  "kephal:subagent",
		Status: status,
		Text:   text,
	})
}

const subagentMaxStoredOutputBytes = subagentMaxOutputBytes * 2

func extractSubagentDiagnosticWarning(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if strings.HasPrefix(s, "{") {
		var obj map[string]any
		if json.Unmarshal([]byte(s), &obj) == nil && obj != nil {
			for _, k := range []string{"message", "error", "detail", "reason"} {
				if v, ok := obj[k].(string); ok && strings.TrimSpace(v) != "" {
					s = strings.TrimSpace(v)
					break
				}
			}
		}
	}
	return truncateRunes(strings.Join(strings.Fields(s), " "), 240)
}

type subagentSink struct {
	sub              *managedSubagent
	controls         chan agent.Control
	readOnly         bool
	parentRunID      string
	collab           *sessionCollabState
	attemptPrefix    string
	progressUpdates  int
	hadActionOrReply bool
}

func (s *subagentSink) setAttemptPrefix(prefix string) {
	s.sub.mu.Lock()
	s.attemptPrefix = prefix
	s.sub.mu.Unlock()
}

func (s *subagentSink) progressSnapshot() (sessionID string, progressUpdates int, hadActionOrReply bool) {
	s.sub.mu.Lock()
	defer s.sub.mu.Unlock()
	return s.sub.providerSessionID, s.progressUpdates, s.hadActionOrReply
}

func (s *subagentSink) Bound(providerID, model string) error {
	trimmedID := strings.TrimSpace(providerID)
	trimmedModel := strings.TrimSpace(model)
	s.sub.mu.Lock()
	if trimmedID != "" {
		s.sub.providerSessionID = trimmedID
	}
	if trimmedModel != "" {
		s.sub.boundModel = trimmedModel
		if s.sub.model != "" && !strings.EqualFold(trimmedModel, s.sub.model) && !strings.HasPrefix(strings.ToLower(trimmedModel), strings.ToLower(s.sub.model)) {
			warn := fmt.Sprintf("runtime bound model %q instead of requested %q", trimmedModel, s.sub.model)
			if len(s.sub.warnings) < 10 && !slices.Contains(s.sub.warnings, warn) {
				s.sub.warnings = append(s.sub.warnings, warn)
			}
		}
	}
	s.sub.mu.Unlock()
	s.sub.emitTimelineUpdate(false)
	return nil
}

func (s *subagentSink) Started(string) error { return nil }

func (s *subagentSink) Approval(req agent.ApprovalRequest) error {
	if s.controls != nil && req.ID != "" {
		offer(s.controls, agent.Control{Kind: "approval", ID: req.ID, Decision: "decline"})
	}
	return nil
}

func (s *subagentSink) ApprovalResolved(string, string) error { return nil }

func (s *subagentSink) Update(u agent.Update) error {
	changed := false
	forwardIdx := 0
	var forwardToolID string
	s.sub.mu.Lock()
	prefix := s.attemptPrefix
	switch u.Kind {
	case "assistant":
		if u.Text != "" {
			if strings.TrimSpace(u.Text) != "" {
				s.progressUpdates++
				s.hadActionOrReply = true
			}
			id := strings.TrimSpace(u.ID)
			if id == "" {
				id = "_default"
			}
			if prefix != "" {
				id = prefix + id
			}
			if s.sub.outputByID == nil {
				s.sub.outputByID = make(map[string]string, 4)
			}
			prev, seen := s.sub.outputByID[id]
			if !seen {
				s.sub.outputOrder = append(s.sub.outputOrder, id)
			}
			if u.Append {
				if s.sub.totalOutputBytes < subagentMaxStoredOutputBytes {
					rem := subagentMaxStoredOutputBytes - s.sub.totalOutputBytes
					add := u.Text
					if len(add) > rem {
						add = truncateUTF8Bytes(add, rem, "\n\n… (output truncated)")
						s.sub.outputTruncated = true
					}
					s.sub.outputByID[id] = prev + add
					s.sub.totalOutputBytes += len(add)
					changed = true
				}
			} else {
				newText := u.Text
				baseOther := s.sub.totalOutputBytes - len(prev)
				if baseOther < 0 {
					baseOther = 0
				}
				rem := subagentMaxStoredOutputBytes - baseOther
				if rem <= 0 {
					rem = 0
					newText = ""
				} else if len(newText) > rem {
					newText = truncateUTF8Bytes(newText, rem, "\n\n… (output truncated)")
					s.sub.outputTruncated = true
				}
				if newText != prev {
					s.sub.outputByID[id] = newText
					s.sub.totalOutputBytes = baseOther + len(newText)
					changed = true
				}
			}
		}
	case "reasoning", "plan":
		if strings.TrimSpace(u.Text) != "" {
			s.progressUpdates++
		}
	case "tool":
		if strings.TrimSpace(u.Text) != "" || strings.TrimSpace(u.Title) != "" {
			s.progressUpdates++
			s.hadActionOrReply = true
		}
		rawID := strings.TrimSpace(u.ID)
		if prefix != "" && rawID != "" {
			rawID = prefix + rawID
		}
		forwardToolID = rawID
		key := fmt.Sprintf("t%d:%s", s.sub.turnCount, rawID)
		if strings.TrimSpace(u.Title) == "" && rawID != "" && s.sub.stepIdx != nil {
			if idx, exists := s.sub.stepIdx[key]; exists && idx >= 0 && idx < len(s.sub.steps) {
				if st := strings.TrimSpace(u.Status); st != "" {
					s.sub.steps[idx].Status = st
					changed = true
				}
			}
		} else if step, ok := extractSubagentChildStep(u); ok {
			if rawID == "" {
				key = fmt.Sprintf("t%d:anon-%d", s.sub.turnCount, s.sub.stepCount)
			}
			if s.sub.stepIdx == nil {
				s.sub.stepIdx = make(map[string]int, 8)
			}
			if idx, exists := s.sub.stepIdx[key]; exists && idx >= 0 && idx < len(s.sub.steps) {
				s.sub.steps[idx] = step
			} else {
				s.sub.stepCount++
				if len(s.sub.steps) < subagentMaxChildSteps {
					s.sub.stepIdx[key] = len(s.sub.steps)
					s.sub.steps = append(s.sub.steps, step)
					s.sub.stepKeys = append(s.sub.stepKeys, key)
				} else {
					if len(s.sub.stepKeys) > 0 {
						delete(s.sub.stepIdx, s.sub.stepKeys[0])
						copy(s.sub.stepKeys, s.sub.stepKeys[1:])
						s.sub.stepKeys[len(s.sub.stepKeys)-1] = key
					}
					copy(s.sub.steps, s.sub.steps[1:])
					s.sub.steps[len(s.sub.steps)-1] = step
					for existingKey, oldIdx := range s.sub.stepIdx {
						if oldIdx > 0 {
							s.sub.stepIdx[existingKey] = oldIdx - 1
						} else {
							delete(s.sub.stepIdx, existingKey)
						}
					}
					s.sub.stepIdx[key] = len(s.sub.steps) - 1
				}
			}
			changed = true
		}
		forwardIdx = s.sub.stepCount
	case "diagnostic":
		lowSt := strings.ToLower(strings.TrimSpace(u.Status))
		lowTitle := strings.ToLower(strings.TrimSpace(u.Title))
		if lowSt == "warning" || lowTitle == "warning" || lowTitle == "reroute" {
			if warn := extractSubagentDiagnosticWarning(u.Text); warn != "" && len(s.sub.warnings) < 10 && !slices.Contains(s.sub.warnings, warn) {
				s.sub.warnings = append(s.sub.warnings, warn)
			}
		}
	}
	s.sub.mu.Unlock()

	if !s.readOnly && s.collab != nil && s.parentRunID != "" && u.Kind == "tool" {
		childU := u
		rawID := forwardToolID
		if rawID == "" {
			rawID = fmt.Sprintf("anon-%d", forwardIdx)
		}
		childU.ID = "vsub:" + s.sub.id + ":" + rawID
		s.collab.ObserveTurnUpdate(s.parentRunID, childU)
	}
	if changed {
		s.sub.emitTimelineUpdate(false)
	}
	return nil
}

func (a *App) buildSubagentPrompt(prompt string, readOnly bool, priorPrompt, priorOutput string) string {
	var parts []string
	if readOnly {
		parts = append(parts, "<kephal_subagent_readonly>\nYou are running as a read-only subagent. Inspect files, run read-only diagnostics/tests if needed, and report findings clearly, but do NOT modify, create, or delete any files.\n</kephal_subagent_readonly>")
	}
	if priorPrompt != "" || priorOutput != "" {
		var b strings.Builder
		b.WriteString("<prior_subagent_turn>\nPrevious task:\n")
		b.WriteString(truncateRunes(priorPrompt, 2000))
		if priorOutput != "" {
			b.WriteString("\n\nYour previous response:\n")
			b.WriteString(truncateRunes(priorOutput, 6000))
		}
		b.WriteString("\n</prior_subagent_turn>")
		parts = append(parts, b.String())
	}
	parts = append(parts, strings.TrimSpace(prompt))
	return strings.Join(parts, "\n\n")
}

func newSubagentExec(runCtx context.Context, turn int) (context.Context, *subagentExec) {
	subCtx, subCancel := context.WithCancel(runCtx)
	return subCtx, &subagentExec{
		turn:     turn,
		done:     make(chan struct{}),
		cancel:   subCancel,
		controls: make(chan agent.Control, 8),
	}
}

func (a *App) launchSubagentExecution(subCtx context.Context, exec *subagentExec, parentRunID string, isReadOnly bool, sub *managedSubagent, adapter agent.Adapter, rtCfg domain.RuntimeConfig, subThread domain.Thread, subPrompt string) {
	sub.emitTimelineUpdate(true)

	go func() {
		defer close(exec.done)
		defer exec.cancel()
		settle := func(status, detail string) {
			sub.mu.Lock()
			sub.status = status
			sub.detail = strings.TrimSpace(detail)
			sub.endedAt = time.Now().UTC()
			snap := sub.snapshotLocked()
			sub.mu.Unlock()
			exec.setTerminal(snap)
			sub.emitTimelineUpdate(true)
		}
		defer func() {
			if rec := recover(); rec != nil {
				slog.Error("panic in subagent execution", "subagent", sub.id, "panic", rec)
				settle("failed", "Internal subagent runtime error.")
			}
		}()

		// Acquire global subagent concurrency slot (cancellable while waiting).
		select {
		case a.subagents.sem <- struct{}{}:
			defer func() { <-a.subagents.sem }()
		case <-subCtx.Done():
			settle("cancelled", "Subagent cancelled before starting.")
			return
		}

		if subCtx.Err() != nil {
			settle("cancelled", "Subagent cancelled.")
			return
		}

		sink := &subagentSink{
			sub:         sub,
			controls:    exec.controls,
			readOnly:    isReadOnly,
			parentRunID: parentRunID,
			collab:      a.collab,
		}
		rtSettings := a.runtimeSettings()
		spec := agent.Spec{
			Thread: subThread,
			Run: domain.Run{
				ID:        "sub-" + domain.ID()[:12],
				Kind:      "agent",
				Input:     subPrompt,
				CreatedAt: time.Now().UTC(),
			},
			Config: rtCfg,
		}
		a.prepareRuntimeSpec(&spec, rtSettings)
		outcome := adapter.Execute(subCtx, spec, sink, exec.controls)
		if agent.ShouldSilentRetry(outcome) {
			silentBackoffs := a.silentRetryBackoffs()
			maxTotalSilent := len(silentBackoffs) * 2
			consecutiveSilent := 0
			totalSilent := 0
			for agent.ShouldSilentRetry(outcome) && subCtx.Err() == nil && !a.isStopping() {
				if len(silentBackoffs) == 0 || consecutiveSilent >= len(silentBackoffs) || totalSilent >= maxTotalSilent {
					break
				}
				delay := silentBackoffs[consecutiveSilent]
				consecutiveSilent++
				totalSilent++
				slog.Warn("transient subagent verification error; scheduling silent retry",
					"runtime", subThread.Runtime, "subagent", sub.id,
					"attempt", consecutiveSilent, "max_attempts", len(silentBackoffs),
					"total_attempts", totalSilent, "delay", delay, "detail", outcome.Detail)
				if waitAutoRetryDelay(subCtx, delay, exec.controls, a.isStopping) {
					outcome = agent.Result(domain.Interrupted, "Stopped during automatic retry.")
					break
				}
				if subCtx.Err() != nil || a.isStopping() {
					break
				}
				if sm, ok := adapter.(agent.SessionManager); ok {
					sm.EvictThread(subThread.ID)
				}
				boundSess, progressBefore, hadActionOrReply := sink.progressSnapshot()
				retrySpec := spec
				if boundSess != "" {
					retrySpec.Thread.ProviderID = boundSess
				}
				if progressBefore > 0 && retrySpec.Thread.ProviderID != "" {
					retrySpec.Run.Input = autoRetryContinuePrompt
				} else if hadActionOrReply && !isReadOnly {
					break
				}
				sink.setAttemptPrefix(fmt.Sprintf("r%d/", totalSilent))
				outcome = adapter.Execute(subCtx, retrySpec, sink, exec.controls)
				_, progressAfter, _ := sink.progressSnapshot()
				if progressAfter > progressBefore {
					consecutiveSilent = 0
				}
			}
			sink.setAttemptPrefix("")
		}

		finalStatus := "completed"
		switch outcome.State {
		case domain.Completed:
			finalStatus = "completed"
		case domain.Cancelled:
			finalStatus = "cancelled"
		case domain.Interrupted:
			finalStatus = "interrupted"
		default:
			finalStatus = "failed"
		}

		settle(finalStatus, outcome.Detail)
	}()
}

func clampSubagentWait(seconds int) time.Duration {
	if seconds < 0 {
		return 0
	}
	if seconds == 0 {
		return subagentMaxWaitChunk
	}
	d := time.Duration(seconds) * time.Second
	if d > subagentMaxWaitChunk {
		return subagentMaxWaitChunk
	}
	return d
}

func waitExecDone(ctx context.Context, exec *subagentExec, wait time.Duration) {
	if exec == nil || exec.done == nil || wait <= 0 {
		return
	}
	select {
	case <-exec.done:
		return
	default:
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-exec.done:
	case <-timer.C:
	case <-ctx.Done():
	}
}

func waitMultipleExecs(ctx context.Context, execs []*subagentExec, waitAll bool, wait time.Duration) bool {
	if len(execs) == 0 {
		return true
	}
	chans := make([]<-chan struct{}, len(execs))
	for i, ex := range execs {
		if ex != nil {
			chans[i] = ex.done
		}
	}
	checkSatisfied := func() bool {
		if waitAll {
			for _, ch := range chans {
				if !isChanClosed(ch) {
					return false
				}
			}
			return true
		}
		for _, ch := range chans {
			if isChanClosed(ch) {
				return true
			}
		}
		return false
	}
	if checkSatisfied() || wait <= 0 {
		return checkSatisfied()
	}

	timer := time.NewTimer(wait)
	defer timer.Stop()

	if waitAll {
		for _, ch := range chans {
			if isChanClosed(ch) {
				continue
			}
			select {
			case <-ch:
			case <-timer.C:
				return checkSatisfied()
			case <-ctx.Done():
				return checkSatisfied()
			}
		}
		return true
	}

	cases := make([]reflect.SelectCase, 0, len(chans)+2)
	cases = append(cases,
		reflect.SelectCase{Dir: reflect.SelectRecv, Chan: reflect.ValueOf(timer.C)},
		reflect.SelectCase{Dir: reflect.SelectRecv, Chan: reflect.ValueOf(ctx.Done())},
	)
	for _, ch := range chans {
		if ch != nil {
			cases = append(cases, reflect.SelectCase{Dir: reflect.SelectRecv, Chan: reflect.ValueOf(ch)})
		}
	}
	_, _, _ = reflect.Select(cases)
	return checkSatisfied()
}

func (a *App) toolListAgents(ctx context.Context, p ToolParams, r domain.Run) (ListAgentsResult, error) {
	parentThread, _ := a.db.Thread(r.ThreadID)
	filterRT := ""
	if strings.TrimSpace(p.Agent) != "" {
		filterRT = resolveSubagentRuntime(p.Agent)
		if filterRT == "" {
			return ListAgentsResult{}, fmt.Errorf("%w: unknown agent %q (supported: %s)",
				domain.ErrInvalid, p.Agent, strings.Join(domain.RegisteredRuntimeIDs(), ", "))
		}
	}
	descs := domain.RegisteredRuntimes()
	var activeDescs []domain.RuntimeDescriptor
	for _, d := range descs {
		if filterRT != "" && d.ID != filterRT {
			continue
		}
		if a.adapters[d.ID] == nil {
			continue
		}
		activeDescs = append(activeDescs, d)
	}
	type probedCatalog struct {
		info     agent.Info
		settings domain.RuntimeSettings
	}
	results := make([]probedCatalog, len(activeDescs))
	catCtx, cancelCat := context.WithTimeout(ctx, 15*time.Second)
	defer cancelCat()
	if len(activeDescs) == 1 {
		results[0].info, results[0].settings = a.ensureRuntimeCatalog(catCtx, activeDescs[0].ID, p.Refresh)
	} else if len(activeDescs) > 1 {
		var wg sync.WaitGroup
		for i, d := range activeDescs {
			wg.Go(func() {
				results[i].info, results[i].settings = a.ensureRuntimeCatalog(catCtx, d.ID, p.Refresh)
			})
		}
		wg.Wait()
	}
	entries := make([]AgentCatalogEntry, 0, len(activeDescs))
	for i, d := range activeDescs {
		info, settings := results[i].info, results[i].settings
		cfg := settings.ConfigFor(d.ID)
		defModel := strings.TrimSpace(cfg.Model)
		if defModel == "" {
			if def, ok := domain.DefaultModel(info.Models); ok {
				defModel = def.ID
			}
		}
		summaries := make([]AgentModelSummary, 0, len(info.Models))
		for _, m := range info.Models {
			summaries = append(summaries, AgentModelSummary{
				ID:                 m.ID,
				Name:               m.Name,
				Aliases:            append([]string(nil), m.Aliases...),
				IsDefault:          m.IsDefault,
				Efforts:            append([]domain.EffortLevel(nil), m.Efforts...),
				DefaultEffort:      m.DefaultEffort,
				ServiceTiers:       append([]domain.ServiceTierOption(nil), m.ServiceTiers...),
				DefaultServiceTier: m.DefaultServiceTier,
			})
		}
		entries = append(entries, AgentCatalogEntry{
			ID:               d.ID,
			Name:             d.Name,
			Available:        info.Available,
			DefaultModel:     defModel,
			DefaultEffort:    cfg.Effort,
			SupportedEfforts: domain.SupportedEfforts(d.ID),
			Models:           summaries,
		})
	}
	return ListAgentsResult{
		ParentRuntime: parentThread.Runtime,
		ParentModel:   parentThread.Model,
		Agents:        entries,
	}, nil
}

func (a *App) toolSubagentStart(ctx context.Context, p ToolParams, r domain.Run) (SubagentResult, error) {
	if a.subagents == nil {
		return SubagentResult{}, domain.ErrInvalid
	}
	prompt := strings.TrimSpace(p.Text)
	if prompt == "" {
		return SubagentResult{}, fmt.Errorf("%w: prompt is required", domain.ErrInvalid)
	}
	if len(prompt) > 32<<10 {
		return SubagentResult{}, fmt.Errorf("%w: prompt exceeds 32 KiB limit", domain.ErrInvalid)
	}

	parentThread, err := a.db.Thread(r.ThreadID)
	if err != nil {
		return SubagentResult{}, err
	}
	rtInput := strings.TrimSpace(p.Agent)
	if rtInput == "" {
		rtInput = parentThread.Runtime
	}
	rt := resolveSubagentRuntime(rtInput)
	if rt == "" || a.adapters[rt] == nil {
		return SubagentResult{}, fmt.Errorf("%w: unknown or unavailable agent %q (supported: %s)",
			domain.ErrInvalid, rtInput, strings.Join(domain.RegisteredRuntimeIDs(), ", "))
	}

	runCtx, parentSink, err := a.subagents.reserveRunSlot(r.ID)
	if err != nil || runCtx == nil {
		if err != nil {
			return SubagentResult{}, err
		}
		return SubagentResult{}, domain.ErrConflict
	}
	committed := false
	defer func() {
		if !committed {
			a.subagents.releaseRunSlot(r.ID)
		}
	}()

	settings := a.runtimeSettings()
	rtCfg := settings.ConfigFor(rt)
	parentCfg := settings.ConfigFor(parentThread.Runtime)

	modelID, modelName, matchedModel, modelWarn, err := a.resolveSubagentModel(ctx, rt, p.Model)
	if err != nil {
		return SubagentResult{}, err
	}
	reqEff, effEff, effWarn, err := resolveSubagentEffort(p.Effort, matchedModel, rtCfg)
	if err != nil {
		return SubagentResult{}, err
	}

	var svcTier domain.ServiceTier
	if strings.TrimSpace(p.ServiceTier) != "" {
		rawTier := domain.ServiceTier(strings.TrimSpace(p.ServiceTier))
		if !domain.ValidServiceTier(rawTier) {
			return SubagentResult{}, fmt.Errorf("%w: unsupported service_tier %q", domain.ErrInvalid, p.ServiceTier)
		}
		svcTier = domain.NormalizeServiceTier(rawTier)
	}

	isReadOnly, permMode := resolveSubagentMode(parentThread, parentCfg, p.ReadOnly, p.Mode)
	var warnings []string
	if modelWarn != "" {
		warnings = append(warnings, modelWarn)
	}
	if effWarn != "" {
		warnings = append(warnings, effWarn)
	}
	if p.ReadOnly != nil && !*p.ReadOnly && isReadOnly {
		warnings = append(warnings, "parent session is in approval-required mode; subagent forced to read-only")
	}
	if !isReadOnly {
		if forcedRO, roWarn := enforceStoredDelegationReadOnly(effectiveRunDelegations(r), rt, modelID, p.ReadOnly); forcedRO {
			isReadOnly = true
			if roWarn != "" {
				warnings = append(warnings, roWarn)
			}
		}
	}

	workdir, err := resolveSubagentWorkdir(parentThread.Worktree, p.Workdir)
	if err != nil {
		return SubagentResult{}, err
	}

	title := strings.TrimSpace(p.Name)
	if title == "" {
		title = truncateRunes(strings.Join(strings.Fields(prompt), " "), 56)
	}
	subID := domain.ID()
	if len(subID) > 16 {
		subID = subID[:16]
	}

	subCtx, exec := newSubagentExec(runCtx, 1)
	sub := &managedSubagent{
		id:             subID,
		entryID:        "vsub-" + subID,
		parentThreadID: parentThread.ID,
		parentRunID:    r.ID,
		parentRuntime:  parentThread.Runtime,
		agentID:        rt,
		agentName:      runtimeDisplayName(rt),
		requestedModel: strings.TrimSpace(p.Model),
		model:          modelID,
		modelName:      modelName,
		requestedEff:   string(reqEff),
		effort:         effEff,
		serviceTier:    svcTier,
		readOnly:       isReadOnly,
		title:          title,
		prompt:         prompt,
		timelinePrompt: prompt,
		workdir:        workdir,
		background:     p.Background,
		collab:         a.collab,
		status:         "running",
		turnCount:      1,
		warnings:       warnings,
		startedAt:      time.Now().UTC(),
		curExec:        exec,
		parentSink:     parentSink,
	}
	a.subagents.commitSubagent(r.ID, sub)
	committed = true

	role := "subagent"
	if isReadOnly {
		role = "subagent-readonly"
	}
	subThread := domain.Thread{
		ID:             "", // ephemeral: never pollute warm subprocess pools
		ProjectID:      parentThread.ProjectID,
		Title:          title,
		Runtime:        rt,
		Model:          modelID,
		Worktree:       workdir,
		Branch:         parentThread.Branch,
		BaseCommit:     parentThread.BaseCommit,
		Role:           role,
		PermissionMode: permMode,
		Effort:         effEff,
		ServiceTier:    svcTier,
	}

	a.launchSubagentExecution(subCtx, exec, r.ID, isReadOnly, sub, a.adapters[rt], rtCfg, subThread, a.buildSubagentPrompt(prompt, isReadOnly, "", ""))

	if !p.Background && p.WaitSeconds >= 0 {
		waitExecDone(ctx, exec, clampSubagentWait(p.WaitSeconds))
	}
	if res, ok := exec.getTerminal(); ok {
		return res, nil
	}
	return sub.snapshot(), nil
}

func (a *App) toolSubagentWait(ctx context.Context, p ToolParams, r domain.Run) (SubagentWaitResult, error) {
	if a.subagents == nil {
		return SubagentWaitResult{}, domain.ErrInvalid
	}
	var ids []string
	seen := make(map[string]bool)
	addID := func(raw string) {
		id := strings.TrimSpace(raw)
		if id != "" && !seen[id] {
			seen[id] = true
			ids = append(ids, id)
		}
	}
	addID(p.ID)
	for _, id := range p.IDs {
		addID(id)
	}
	if len(ids) == 0 {
		return SubagentWaitResult{}, fmt.Errorf("%w: subagent_id or subagent_ids is required", domain.ErrInvalid)
	}

	subs := make([]*managedSubagent, 0, len(ids))
	for _, id := range ids {
		sub, ok := a.subagents.lookupForThread(id, r.ThreadID)
		if !ok {
			return SubagentWaitResult{}, fmt.Errorf("%w: subagent %q not found", domain.ErrNotFound, id)
		}
		subs = append(subs, sub)
	}
	execs := make([]*subagentExec, len(subs))
	for i, sub := range subs {
		sub.mu.Lock()
		execs[i] = sub.curExec
		sub.mu.Unlock()
	}

	waitAll := true
	if p.WaitAll != nil {
		waitAll = *p.WaitAll
	}
	done := waitMultipleExecs(ctx, execs, waitAll, clampSubagentWait(p.WaitSeconds))
	results := make([]SubagentResult, 0, len(subs))
	for i, sub := range subs {
		if res, ok := execs[i].getTerminal(); ok {
			results = append(results, res)
			continue
		}
		results = append(results, sub.snapshot())
	}
	return SubagentWaitResult{
		Done:     done,
		TimedOut: !done,
		Results:  results,
	}, nil
}

func (a *App) toolSubagentStatus(p ToolParams, r domain.Run) (any, error) {
	if a.subagents == nil {
		return SubagentListResult{Subagents: []SubagentResult{}}, nil
	}
	if id := strings.TrimSpace(p.ID); id != "" {
		sub, ok := a.subagents.lookupForThread(id, r.ThreadID)
		if !ok {
			return nil, fmt.Errorf("%w: subagent %q not found", domain.ErrNotFound, id)
		}
		return sub.snapshot(), nil
	}
	subs := a.subagents.listForThread(r.ThreadID)
	out := make([]SubagentResult, 0, len(subs))
	for _, sub := range subs {
		out = append(out, sub.snapshot())
	}
	return SubagentListResult{Subagents: out}, nil
}

func (a *App) toolSubagentFollowup(ctx context.Context, p ToolParams, r domain.Run) (SubagentResult, error) {
	if a.subagents == nil {
		return SubagentResult{}, domain.ErrInvalid
	}
	id := strings.TrimSpace(p.ID)
	prompt := strings.TrimSpace(p.Text)
	if id == "" || prompt == "" {
		return SubagentResult{}, fmt.Errorf("%w: subagent_id and prompt are required", domain.ErrInvalid)
	}
	if len(prompt) > 32<<10 {
		return SubagentResult{}, fmt.Errorf("%w: prompt exceeds 32 KiB limit", domain.ErrInvalid)
	}
	sub, ok := a.subagents.lookupForThread(id, r.ThreadID)
	if !ok {
		return SubagentResult{}, fmt.Errorf("%w: subagent %q not found", domain.ErrNotFound, id)
	}
	ad := a.adapters[sub.agentID]
	if ad == nil {
		return SubagentResult{}, fmt.Errorf("%w: agent %q is unavailable", domain.ErrInvalid, sub.agentID)
	}
	runCtx, _, ok := a.subagents.getRun(r.ID)
	if !ok || runCtx == nil {
		return SubagentResult{}, domain.ErrConflict
	}

	parentThread, err := a.db.Thread(r.ThreadID)
	if err != nil {
		return SubagentResult{}, err
	}
	settings := a.runtimeSettings()
	rtCfg := settings.ConfigFor(sub.agentID)
	parentCfg := settings.ConfigFor(parentThread.Runtime)

	sub.mu.Lock()
	if sub.status == "running" {
		sub.mu.Unlock()
		return SubagentResult{}, fmt.Errorf("%w: subagent %q is still running", domain.ErrConflict, id)
	}
	curModel := sub.model
	effModel := sub.model
	if effModel == "" {
		effModel = sub.boundModel
	}
	prevRO := sub.readOnly
	prevWorkdir := sub.workdir
	curTurn := sub.turnCount
	sub.mu.Unlock()

	var (
		updateEffort bool
		newReqEff    domain.EffortLevel
		newEffEff    domain.EffortLevel
		effWarn      string
	)
	if strings.TrimSpace(p.Effort) != "" {
		var matchedModel *domain.ModelInfo
		if curModel != "" {
			if info, _ := a.ensureRuntimeCatalog(ctx, sub.agentID, false); len(info.Models) > 0 {
				if m, found := matchModelFromCatalog(info.Models, curModel); found {
					cp := m
					matchedModel = &cp
				}
			}
		}
		var err error
		newReqEff, newEffEff, effWarn, err = resolveSubagentEffort(p.Effort, matchedModel, rtCfg)
		if err != nil {
			return SubagentResult{}, err
		}
		updateEffort = true
	}

	var (
		requestedROPtr = p.ReadOnly
		modeHint       = p.Mode
	)
	if requestedROPtr == nil && strings.TrimSpace(modeHint) == "" {
		ro := prevRO
		requestedROPtr = &ro
	}
	effectiveRO, permMode := resolveSubagentMode(parentThread, parentCfg, requestedROPtr, modeHint)
	var roWarn string
	if prevRO && !effectiveRO {
		effectiveRO = true
	}
	if requestedROPtr != nil && !*requestedROPtr && effectiveRO && !prevRO {
		roWarn = "parent session is in approval-required mode; subagent forced to read-only"
	}
	if !effectiveRO {
		if forcedRO, warn := enforceStoredDelegationReadOnly(effectiveRunDelegations(r), sub.agentID, effModel, p.ReadOnly); forcedRO {
			effectiveRO = true
			if warn != "" {
				roWarn = warn
			}
		}
	}

	workdir := prevWorkdir
	if workdir != "" {
		var werr error
		workdir, werr = resolveSubagentWorkdir(parentThread.Worktree, workdir)
		if werr != nil {
			return SubagentResult{}, werr
		}
	}

	subCtx, exec := newSubagentExec(runCtx, curTurn+1)

	var (
		providerSessionID string
		launchModel       string
		effort            domain.EffortLevel
		svcTier           domain.ServiceTier
		isReadOnly        bool
		title             string
		priorPrompt       string
		prevOut           string
	)
	if err := a.subagents.reparentForFollowup(r.ID, sub, exec, func(parentSink *streamSink) error {
		if sub.turnCount != curTurn {
			return domain.ErrConflict
		}
		if updateEffort {
			sub.requestedEff = string(newReqEff)
			sub.effort = newEffEff
			if effWarn != "" && !slices.Contains(sub.warnings, effWarn) {
				sub.warnings = append(sub.warnings, effWarn)
			}
		}
		if !prevRO && effectiveRO {
			sub.providerSessionID = ""
		}
		sub.readOnly = effectiveRO
		if roWarn != "" && !slices.Contains(sub.warnings, roWarn) {
			sub.warnings = append(sub.warnings, roWarn)
		}

		prevOut = sub.currentTurnOutputLocked()
		prevCombined := sub.combinedOutputLocked()
		if prevCombined != "" {
			sub.priorTranscript = prevCombined + "\n\n---\n\n**Follow-up:** " + prompt
		} else {
			sub.priorTranscript = "**Follow-up:** " + prompt
		}
		sub.timelinePrompt = sub.timelinePrompt + "\n\n[Follow-up] " + prompt
		priorPrompt = sub.prompt
		sub.prompt = prompt
		sub.outputOrder = nil
		sub.outputByID = nil
		sub.totalOutputBytes = 0
		sub.outputTruncated = false
		sub.turnCount++
		sub.status = "running"
		sub.detail = ""
		sub.endedAt = time.Time{}
		sub.background = p.Background
		sub.parentSink = parentSink

		providerSessionID = sub.providerSessionID
		launchModel = sub.model
		if launchModel == "" {
			launchModel = sub.boundModel
		}
		effort = sub.effort
		svcTier = sub.serviceTier
		isReadOnly = sub.readOnly
		title = sub.title
		return nil
	}); err != nil {
		exec.cancel()
		return SubagentResult{}, err
	}

	role := "subagent"
	if isReadOnly {
		role = "subagent-readonly"
	}
	subThread := domain.Thread{
		ID:             "",
		ProjectID:      parentThread.ProjectID,
		Title:          title,
		Runtime:        sub.agentID,
		Model:          launchModel,
		ProviderID:     providerSessionID,
		Worktree:       workdir,
		Branch:         parentThread.Branch,
		BaseCommit:     parentThread.BaseCommit,
		Role:           role,
		PermissionMode: permMode,
		Effort:         effort,
		ServiceTier:    svcTier,
	}

	// Only bridge prior turn context when the provider did not bind a native resumable session ID.
	var fullPrompt string
	if providerSessionID != "" {
		fullPrompt = a.buildSubagentPrompt(prompt, isReadOnly, "", "")
	} else {
		fullPrompt = a.buildSubagentPrompt(prompt, isReadOnly, priorPrompt, prevOut)
	}
	a.launchSubagentExecution(subCtx, exec, r.ID, isReadOnly, sub, ad, rtCfg, subThread, fullPrompt)

	if !p.Background && p.WaitSeconds >= 0 {
		waitExecDone(ctx, exec, clampSubagentWait(p.WaitSeconds))
	}
	if res, ok := exec.getTerminal(); ok {
		return res, nil
	}
	return sub.snapshot(), nil
}

func (a *App) toolSubagentCancel(p ToolParams, r domain.Run) (SubagentResult, error) {
	if a.subagents == nil {
		return SubagentResult{}, domain.ErrInvalid
	}
	id := strings.TrimSpace(p.ID)
	if id == "" {
		return SubagentResult{}, fmt.Errorf("%w: subagent_id is required", domain.ErrInvalid)
	}
	sub, ok := a.subagents.lookupForThread(id, r.ThreadID)
	if !ok {
		return SubagentResult{}, fmt.Errorf("%w: subagent %q not found", domain.ErrNotFound, id)
	}
	sub.mu.Lock()
	running := sub.status == "running"
	exec := sub.curExec
	sub.mu.Unlock()

	if running && exec != nil {
		if exec.controls != nil {
			offer(exec.controls, agent.Control{Kind: "cancel"})
		}
		if exec.cancel != nil {
			exec.cancel()
		}
	}
	return sub.snapshot(), nil
}

func isASCIIAlnum(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9')
}

func containsASCIIWord(lower, word string) bool {
	if word == "" || len(lower) < len(word) {
		return false
	}
	offset := 0
	for offset <= len(lower)-len(word) {
		idx := strings.Index(lower[offset:], word)
		if idx < 0 {
			return false
		}
		start := offset + idx
		end := start + len(word)
		beforeOK := start == 0 || !isASCIIAlnum(lower[start-1])
		afterOK := end == len(lower) || !isASCIIAlnum(lower[end])
		if beforeOK && afterOK {
			return true
		}
		offset = start + 1
	}
	return false
}

func shouldInjectSubagentDelegationHint(input string) bool {
	lower := strings.ToLower(strings.TrimSpace(input))
	if lower == "" {
		return false
	}
	for _, kw := range []string{
		"subagent", "sub-agent", "sub agent",
		"子代理", "子智能体", "子任务", "委派", "派发", "分派", "多代理",
		"跨agent", "跨 agent", "delegate", "delegation", "antigravity",
	} {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	for _, word := range []string{"codex", "claude", "agy", "pi", "dim", "astra", "opus", "sonnet", "gemini"} {
		if containsASCIIWord(lower, word) {
			return true
		}
	}
	return false
}

func subagentMCPToolRefs(rt string) (toolRef, listRef string) {
	server := domain.BuiltinWorkspaceMCPID
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "agy":
		return fmt.Sprintf("`call_mcp_tool` with `ServerName: %q`, `ToolName: \"delegate_task\"`", server), "`" + server + "` / `list_agents`"
	case "claude", "pi":
		prefix := "`mcp__" + server + "__"
		return prefix + "delegate_task`", prefix + "list_agents`"
	default:
		return "`" + server + "` MCP tool `delegate_task`", "`list_agents`"
	}
}

// appendSubagentDelegationContext injects either:
//  1. An explicit every-turn `<kephal_agent_mention_directive>` whenever structured `delegations`
//     are attached or `rawUserInput` contains `@<agent>` mentions (pre-resolving cached models & efforts).
//  2. Otherwise, a lazy one-time `<kephal_subagent_delegation>` hint on the first turn of a
//     thread+runtime that expresses natural-language subagent/cross-agent delegation intent.
func (a *App) appendSubagentRecoveryOrDelegationContext(t domain.Thread, hasWorkspaceMCP bool, r domain.Run, specInput string) string {
	if !hasWorkspaceMCP || a.subagents == nil || t.Role != "" {
		return specInput
	}
	if subs := a.subagents.listForRun(r.ID); len(subs) > 0 {
		rt := strings.ToLower(strings.TrimSpace(t.Runtime))
		toolRef, _ := subagentMCPToolRefs(rt)
		var b strings.Builder
		b.WriteString("<kephal_subagent_recovery>\n")
		b.WriteString("The previous turn attempt crashed or was interrupted, and the following Kephal subagent(s) were already started for this turn:\n")
		for _, s := range subs {
			mode := "writable"
			if s.ReadOnly {
				mode = "read-only"
			}
			fmt.Fprintf(&b, "- subagent_id=%q agent=%q status=%q mode=%s", s.SubagentID, s.Agent, s.Status, mode)
			if s.Title != "" {
				fmt.Fprintf(&b, " title=%q", s.Title)
			}
			b.WriteByte('\n')
		}
		fmt.Fprintf(&b, "Call `subagent_status` / `subagent_wait` on any needed subagent(s) above instead of respawning duplicates with %s.\n", toolRef)
		b.WriteString("</kephal_subagent_recovery>\n\n")
		b.WriteString(specInput)
		return b.String()
	}
	return a.appendSubagentDelegationContext(t, hasWorkspaceMCP, r.Delegations, r.Input, specInput)
}

func (a *App) appendSubagentDelegationContext(t domain.Thread, hasWorkspaceMCP bool, delegations []domain.AgentMention, rawUserInput, specInput string) string {
	return a.delegationContextWithSettings(t, hasWorkspaceMCP, delegations, rawUserInput, specInput, a.runtimeSettings())
}

func (a *App) delegationContextWithSettings(t domain.Thread, hasWorkspaceMCP bool, delegations []domain.AgentMention, rawUserInput, specInput string, rtSettings domain.RuntimeSettings) string {
	if !hasWorkspaceMCP || a.subagents == nil || t.Role != "" {
		return specInput
	}
	rt := strings.ToLower(strings.TrimSpace(t.Runtime))
	if rt == "" {
		return specInput
	}

	toolRef, listRef := subagentMCPToolRefs(rt)

	var merged []domain.AgentMention
	type mentionKey struct {
		agent, model string
		effort       domain.EffortLevel
		roState      int
	}
	seen := make(map[mentionKey]bool, len(delegations)+2)
	addUnique := func(m domain.AgentMention) {
		ag := domain.ResolveAgentMentionAlias(m.Agent)
		if ag == "" {
			return
		}
		m.Agent = ag
		m.Model = strings.Join(strings.Fields(m.Model), " ")
		m.Effort = domain.NormalizeEffortLevel(m.Effort)
		roState := 0
		if m.ReadOnly != nil {
			if *m.ReadOnly {
				roState = 2
			} else {
				roState = 1
			}
		}
		k := mentionKey{agent: m.Agent, model: strings.ToLower(m.Model), effort: m.Effort, roState: roState}
		if seen[k] {
			return
		}
		seen[k] = true
		merged = append(merged, m)
	}
	for _, d := range delegations {
		addUnique(d)
	}
	if _, isPeer := domain.ParsePeerMessage(rawUserInput); !isPeer {
		for _, m := range domain.ParseAgentMentions(rawUserInput) {
			addUnique(m)
		}
	}

	if len(merged) > 0 {
		a.subagents.markHintSent(t.ID + ":" + rt)

		cached := a.cachedRuntimes(rtSettings, "")

		var b strings.Builder
		b.WriteString("<kephal_agent_mention_directive>\n")
		fmt.Fprintf(&b, "The user explicitly `@`-mentioned the following Kephal agent(s) to run as delegated subagent(s) for this turn. You MUST delegate the requested subtask(s) by calling %s rather than answering on their behalf or using runtime-native single-agent tools.\n", toolRef)
		for idx, m := range merged {
			label := "@" + m.Agent
			if m.Model != "" {
				label += "/" + m.Model
			}
			if m.Effort != "" {
				label += ":" + string(m.Effort)
			}
			fmt.Fprintf(&b, "%d. Mention `%s` -> agent=%q", idx+1, label, m.Agent)
			var matchedPtr *domain.ModelInfo
			if m.Model != "" {
				if info, ok := cached[m.Agent]; ok && len(info.Models) > 0 {
					if matched, ok := matchModelFromCatalog(info.Models, m.Model); ok {
						cp := matched
						matchedPtr = &cp
						if matched.Name != "" && !strings.EqualFold(matched.Name, matched.ID) {
							fmt.Fprintf(&b, ", model=%q (name: %q)", matched.ID, matched.Name)
						} else {
							fmt.Fprintf(&b, ", model=%q", matched.ID)
						}
					} else {
						fmt.Fprintf(&b, ", model=%q", m.Model)
					}
				} else {
					fmt.Fprintf(&b, ", model=%q", m.Model)
				}
			}
			if m.Effort != "" {
				if _, eff, _, err := resolveSubagentEffort(string(m.Effort), matchedPtr, rtSettings.ConfigFor(m.Agent)); err == nil && eff != "" {
					fmt.Fprintf(&b, ", effort=%q", string(eff))
				} else {
					fmt.Fprintf(&b, ", effort=%q", string(m.Effort))
				}
			}
			if m.ReadOnly != nil {
				fmt.Fprintf(&b, ", read_only=%v", *m.ReadOnly)
			}
			if m.Model == "" && m.Effort == "" {
				b.WriteString(" (infer model/effort from the user's message if specified, or omit to use defaults)")
			}
			b.WriteByte('\n')
		}
		if len(merged) > 1 {
			b.WriteString("Multiple `@agent` delegations detected: launch independent subtasks concurrently with `background: true` and collect them with `subagent_wait`.\n")
		}
		fmt.Fprintf(&b, "Use `read_only: true` for review/audit/analysis tasks unless file edits are explicitly requested. You may call %s to inspect other models, and follow any remaining main-agent instructions after collecting the subagent results.\n", listRef)
		b.WriteString("</kephal_agent_mention_directive>\n\n")
		b.WriteString(specInput)
		return b.String()
	}

	if !shouldInjectSubagentDelegationHint(rawUserInput) {
		return specInput
	}
	if a.subagents.markHintSent(t.ID + ":" + rt) {
		return specInput
	}

	var avail []string
	for _, d := range domain.RegisteredRuntimes() {
		if a.adapters[d.ID] != nil {
			avail = append(avail, d.ID)
		}
	}
	sort.Strings(avail)
	availList := strings.Join(avail, ", ")
	if availList == "" {
		availList = "codex, claude, agy, pi"
	}

	var b strings.Builder
	b.WriteString("<kephal_subagent_delegation>\n")
	fmt.Fprintf(&b, "To delegate work to a specific coding agent, model, or thinking effort in Kephal (available agents: %s), call %s rather than your runtime-native single-agent tool.\n", availList, toolRef)
	b.WriteString("Parameters: `agent` (e.g. `codex`, `claude`, `agy`, `pi`), `model` (exact ID or display name like `\"Astra 6.2\"`), `effort` (`low`|`medium`|`high`|`xhigh`|`max`|`ultra`), `read_only` (`true` for reviews/audits), `background` (`true` for parallel tasks + `subagent_wait`), `title`, `prompt`.\n")
	fmt.Fprintf(&b, "Use %s to inspect exact models/efforts, and `subagent_status` / `subagent_followup` / `subagent_cancel` to manage delegated subagents.\n", listRef)
	b.WriteString("</kephal_subagent_delegation>\n\n")
	b.WriteString(specInput)
	return b.String()
}
