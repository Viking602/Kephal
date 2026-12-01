package dim

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

const approvalTTL = 10 * time.Minute

type blockStreamState struct {
	committedRunes int
	emittedRunes   int
	pendingOffset  int
	pendingText    string
	hasPending     bool
}

func (s *blockStreamState) applyProgress(offset int, text string) string {
	if offset < 0 {
		offset = 0
	}
	if offset > s.emittedRunes {
		s.pendingOffset = offset
		s.pendingText = text
		s.hasPending = true
		return ""
	}
	skip := s.emittedRunes - offset
	delta := sliceRunesFrom(text, skip)
	s.emittedRunes += utf8.RuneCountInString(delta)
	s.hasPending = false
	return delta
}

func (s *blockStreamState) applyCommitted(delta string) string {
	oldCommitted := s.committedRunes
	dRunes := utf8.RuneCountInString(delta)
	newCommitted := oldCommitted + dRunes
	s.committedRunes = newCommitted

	var out strings.Builder
	if s.emittedRunes < newCommitted {
		skip := s.emittedRunes - oldCommitted
		if skip < 0 {
			skip = 0
		}
		missing := sliceRunesFrom(delta, skip)
		out.WriteString(missing)
		s.emittedRunes = newCommitted
	}
	if s.hasPending && s.pendingOffset <= s.emittedRunes {
		tail := sliceRunesFrom(s.pendingText, s.emittedRunes-s.pendingOffset)
		if tail != "" {
			out.WriteString(tail)
			s.emittedRunes += utf8.RuneCountInString(tail)
		}
		s.hasPending = false
	}
	return out.String()
}

type dimToolState struct {
	id         string
	name       string
	input      string
	output     string
	status     string
	exitCode   *int
	dispatched bool
}

type pendingQuestionEntry struct {
	branchID  string
	requestID string
	callID    string
	questions []dimQuestion
}

type dimTurn struct {
	spec             agent.Spec
	sink             agent.Sink
	rpc              *rpcClient
	sessionID        string
	branchID         string
	ephemeral        bool
	model            string
	customBoundModel string
	ctxWindow        int64
	speed            *agent.SpeedTracker
	lastUsageAt      time.Time
	seq              int
	openKind         string
	openID           string
	textStreams      map[string]*blockStreamState
	thinkingStreams  map[string]*blockStreamState
	tools            map[string]*dimToolState
	pendingApprovals map[string]string
	pendingQuestions map[string]pendingQuestionEntry
	pendingInputID   string
	pendingSteers    map[string]bool
	activeTurnID     string
	cancelling       bool
	usageTotal       domain.UsageMetrics
	lastStepUsage    domain.UsageMetrics
	hasUsage         bool
	lastError        string
	turnEnded        bool
	turnEndStatus    string
	turnEndReason    string
}

func executeTurn(
	ctx context.Context,
	spec agent.Spec,
	sink agent.Sink,
	controls <-chan agent.Control,
	exe string,
	endpointOverride string,
	manager *daemonManager,
) (outcome agent.Outcome, retryable bool) {
	if ctx.Err() != nil {
		return agent.StoppedOutcome(ctx), false
	}

	res, err := resolveDimExecutable(firstNonEmpty(spec.Config.Executable, exe))
	if err != nil && endpointOverride == "" {
		return agent.Result(domain.Failed, "DimAgent executable not found: "+err.Error()), false
	}

	var profileEnv []domain.EnvVar
	profileEnv = append(profileEnv, spec.Config.Env...)
	if spec.Profile != nil {
		profileEnv = append(profileEnv, spec.Profile.Env...)
	}

	rpc, _, err := manager.connect(ctx, res, profileEnv, endpointOverride)
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), agent.IsTransientRetryableError(err.Error())
	}

	role := strings.ToLower(strings.TrimSpace(spec.Thread.Role))
	ephemeral := role == "title" || role == "reviewer"

	t := &dimTurn{
		spec:             spec,
		sink:             sink,
		rpc:              rpc,
		branchID:         "main",
		ephemeral:        ephemeral,
		model:            strings.TrimSpace(firstNonEmpty(spec.Thread.Model, spec.Config.Model)),
		speed:            agent.NewSpeedTracker(time.Now(), ""),
		textStreams:      make(map[string]*blockStreamState),
		thinkingStreams:  make(map[string]*blockStreamState),
		tools:            make(map[string]*dimToolState),
		pendingApprovals: make(map[string]string),
		pendingQuestions: make(map[string]pendingQuestionEntry),
		pendingSteers:    make(map[string]bool),
	}

	if err := t.openSession(ctx); err != nil {
		return agent.Result(domain.Failed, err.Error()), agent.IsTransientRetryableError(err.Error())
	}
	if t.ephemeral {
		defer func() {
			delCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			_ = t.rpc.Call(delCtx, "session.delete", sessionDeleteParams{SessionID: t.sessionID}, nil)
		}()
	}

	if t.ctxWindow <= 0 {
		t.ctxWindow = domain.InferModelContextWindow("dim", t.model)
	}
	_ = sink.Bound(t.sessionID, firstNonEmpty(t.customBoundModel, t.model))

	// Attach turn-scoped MCP servers via Dim's TemporaryMcp lease protocol.
	if spec.Profile != nil && !ephemeral && len(spec.Profile.MCPServers) > 0 {
		detachMCP, mcpErr := attachTemporaryMCP(ctx, t.rpc, t.sessionID, spec.Profile.MCPServers)
		if mcpErr != nil {
			t.seq++
			_ = sink.Update(agent.Update{
				ID:     fmt.Sprintf("dim-mcp-warn-%d", t.seq),
				Kind:   "event",
				Title:  "mcp",
				Text:   marshalJSONString(map[string]any{"level": "warning", "message": "Temporary MCP attach failed: " + mcpErr.Error()}),
				Status: "failed",
			})
		} else {
			defer detachMCP()
		}
	}

	events, unsub := t.rpc.Subscribe(t.sessionID)
	defer unsub()

	prompt := strings.TrimSpace(spec.Run.Input)
	if len(spec.Run.Skills) > 0 {
		prompt = agent.FormatSkillsForStreamPrompt("dim", prompt, spec.Run.Skills)
	}
	if strings.HasPrefix(prompt, "/compact") && (prompt == "/compact" || strings.HasPrefix(prompt, "/compact ")) {
		return t.runCompact(ctx), false
	}

	content, err := t.buildUserContent(ctx, prompt)
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), false
	}
	if len(content) == 0 {
		return agent.Result(domain.Failed, "empty user input"), false
	}

	subID, err := newUUIDv4()
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), false
	}
	var subRes sessionSubmitResult
	if err := t.rpc.Call(ctx, "session.submit", sessionSubmitParams{
		SessionID:    t.sessionID,
		SubmissionID: subID,
		BranchID:     t.branchID,
		User:         &userInputWire{Content: content},
		Mode:         "queue",
	}, &subRes); err != nil {
		return agent.Result(domain.Failed, "dim session.submit failed: "+err.Error()), agent.IsTransientRetryableError(err.Error())
	}
	t.pendingInputID = subRes.Event.ID

	return t.loop(ctx, controls, events)
}

func (t *dimTurn) openSession(ctx context.Context) error {
	mode := domain.EffectiveMode(t.spec.Thread.PermissionMode, t.spec.Config.Mode)
	effort := domain.EffectiveEffort(t.spec.Thread.Effort, t.spec.Config.Effort)
	requestedTier := domain.TierStandard
	if !strings.EqualFold(strings.TrimSpace(t.spec.Thread.Role), "title") {
		requestedTier = domain.EffectiveServiceTier(t.spec.Thread.ServiceTier, t.spec.Config.ServiceTier)
	}

	cwd := strings.TrimSpace(t.spec.Thread.Worktree)
	if cwd == "" && t.spec.Profile != nil {
		cwd = strings.TrimSpace(t.spec.Profile.WorkDir)
	}
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	if abs, err := filepath.Abs(cwd); err == nil {
		cwd = abs
	}

	resolvedSel, startup, customBound, ctxWin, customTier := resolveDimCustomModelWithTier(t.spec, t.model, requestedTier)
	if customBound != "" {
		t.customBoundModel = customBound
	}
	if ctxWin > 0 && t.ctxWindow <= 0 {
		t.ctxWindow = ctxWin
	}
	if startup != nil {
		if customTier == domain.TierFast || customTier == domain.TierUltrafast {
			t.speed = agent.NewSpeedTracker(time.Now(), string(customTier))
		}
	}

	if !t.ephemeral && strings.TrimSpace(t.spec.Thread.ProviderID) != "" {
		var attachRes sessionAttachResult
		err := t.rpc.Call(ctx, "session.attach", sessionAttachParams{
			SessionID: t.spec.Thread.ProviderID,
		}, &attachRes)
		if err == nil {
			t.sessionID = attachRes.SessionID
			if attachRes.DefaultBranch != nil && attachRes.DefaultBranch.BranchID != "" {
				t.branchID = attachRes.DefaultBranch.BranchID
			}
			if attachRes.Model.ModelID != "" {
				t.model = joinModelID(attachRes.Model)
			}
			var prevTier domain.ServiceTier
			if attachRes.ModelPreferences != nil {
				prevTier = domain.NormalizeServiceTier(domain.ServiceTier(attachRes.ModelPreferences.ServiceTier))
			}
			return t.syncResumedConfig(ctx, mode, effort, requestedTier, prevTier, resolvedSel, startup)
		}
		var rpcErr *rpcError
		if !errors.As(err, &rpcErr) || !rpcErr.isSessionNotFound() {
			return err
		}
	}

	params := sessionCreateParams{
		Cwd:              cwd,
		Model:            resolvedSel,
		Startup:          startup,
		PermissionPolicy: &permissionPolicyWire{Preset: mapPermissionPreset(t.spec.Thread.Role, mode)},
	}
	nativeTier := domain.TierStandard
	if startup == nil && (requestedTier == domain.TierFast || requestedTier == domain.TierUltrafast) {
		nativeTier = requestedTier
	}
	params.ModelPreferences = buildDimModelPreferenceUpdate(effort, nativeTier, false)
	if t.ephemeral {
		f := false
		params.Interactive = &f
		if role := strings.ToLower(strings.TrimSpace(t.spec.Thread.Role)); role == "title" || role == "reviewer" {
			emptyTools := []string{}
			params.Tools = &emptyTools
		}
	}

	var createRes sessionCreateResult
	if err := t.rpc.Call(ctx, "session.create", params, &createRes); err != nil {
		if nativeTier != domain.TierStandard && isDimUnsupportedServiceTierError(err) {
			nativeTier = domain.TierStandard
			params.ModelPreferences = buildDimModelPreferenceUpdate(effort, domain.TierStandard, false)
			if retryErr := t.rpc.Call(ctx, "session.create", params, &createRes); retryErr != nil {
				return retryErr
			}
		} else {
			return err
		}
	}
	if startup == nil && (nativeTier == domain.TierFast || nativeTier == domain.TierUltrafast) {
		t.speed = agent.NewSpeedTracker(time.Now(), string(nativeTier))
	}
	t.sessionID = createRes.SessionID
	if createRes.Model.ModelID != "" {
		t.model = joinModelID(createRes.Model)
	}
	return nil
}

func (t *dimTurn) syncResumedConfig(ctx context.Context, mode domain.PermissionMode, effort domain.EffortLevel, requestedTier, prevTier domain.ServiceTier, resolvedSel *modelSelectionWire, startup *startupInputWire) error {
	wantPreset := mapPermissionPreset(t.spec.Thread.Role, mode)
	var perm permissionResult
	if err := t.rpc.Call(ctx, "session.permission.get", permissionGetParams{
		SessionID: t.sessionID,
		BranchID:  t.branchID,
	}, &perm); err == nil && perm.Policy.Preset != wantPreset {
		perm.Policy.Preset = wantPreset
		_ = t.rpc.Call(ctx, "session.permission.update", permissionUpdateParams{
			SessionID:       t.sessionID,
			BranchID:        t.branchID,
			ExpectedVersion: perm.Version,
			Policy:          perm.Policy,
		}, nil)
	}
	if startup != nil && resolvedSel != nil {
		upd := modelUpdateParams{
			SessionID: t.sessionID,
			BranchID:  t.branchID,
			ModelID:   resolvedSel.ModelID,
			Startup:   startup,
		}
		if effort != domain.EffortDefault {
			upd.ModelPreferences = &modelPreferenceUpdateWire{ReasoningEffort: mapEffortValue(effort)}
		}
		if err := t.rpc.Call(ctx, "session.model.update", upd, nil); err != nil {
			return fmt.Errorf("DimAgent could not select model %s: %w", t.customBoundModel, err)
		}
		t.model = resolvedSel.ModelID
		return nil
	}
	if resolvedSel != nil {
		wantFull := joinModelID(modelIDWire{ProviderID: resolvedSel.Provider, ModelID: resolvedSel.ModelID})
		resetToStd := requestedTier == domain.TierStandard && (prevTier == domain.TierFast || prevTier == domain.TierUltrafast)
		tierChanged := (requestedTier == domain.TierFast || requestedTier == domain.TierUltrafast) || resetToStd
		if wantFull != "" && !strings.EqualFold(wantFull, t.model) || effort != domain.EffortDefault || tierChanged {
			upd := modelUpdateParams{
				SessionID:        t.sessionID,
				BranchID:         t.branchID,
				ProviderID:       resolvedSel.Provider,
				ModelID:          resolvedSel.ModelID,
				ModelPreferences: buildDimModelPreferenceUpdate(effort, requestedTier, resetToStd),
			}
			err := t.rpc.Call(ctx, "session.model.update", upd, nil)
			if err != nil && tierChanged && isDimUnsupportedServiceTierError(err) {
				requestedTier = domain.TierStandard
				upd.ModelPreferences = buildDimModelPreferenceUpdate(effort, domain.TierStandard, false)
				if wantFull != "" && !strings.EqualFold(wantFull, t.model) || upd.ModelPreferences != nil {
					err = t.rpc.Call(ctx, "session.model.update", upd, nil)
				} else {
					err = nil
				}
			}
			if err == nil {
				if wantFull != "" {
					t.model = wantFull
				}
				if requestedTier == domain.TierFast || requestedTier == domain.TierUltrafast {
					t.speed = agent.NewSpeedTracker(time.Now(), string(requestedTier))
				}
			}
		}
	}
	return nil
}

func buildDimModelPreferenceUpdate(effort domain.EffortLevel, tier domain.ServiceTier, sendDefaultTier bool) *modelPreferenceUpdateWire {
	var prefs modelPreferenceUpdateWire
	hasAny := false
	if effort != domain.EffortDefault {
		prefs.ReasoningEffort = mapEffortValue(effort)
		hasAny = true
	}
	if wire := domain.CodexWireServiceTier(tier); wire != "" {
		prefs.ServiceTier = wire
		hasAny = true
	} else if sendDefaultTier {
		prefs.ServiceTier = "default"
		hasAny = true
	}
	if !hasAny {
		return nil
	}
	return &prefs
}

func isDimUnsupportedServiceTierError(err error) bool {
	if err == nil {
		return false
	}
	low := strings.ToLower(err.Error())
	return strings.Contains(low, "service tier") && strings.Contains(low, "not supported")
}

func resolveDimCustomServiceTier(prov domain.CustomModelProvider, entry domain.CustomModelEntry, effAPI domain.ProviderAPI, requested domain.ServiceTier) domain.ServiceTier {
	tier := domain.EffectiveServiceTier(requested, domain.TierStandard)
	if tier != domain.TierFast && tier != domain.TierUltrafast {
		return domain.TierStandard
	}
	if effAPI != domain.ProviderAPIOpenAIResponses && effAPI != domain.ProviderAPIOpenAICompletions {
		return domain.TierStandard
	}
	if len(entry.ServiceTiers) > 0 && entry.SupportsServiceTier(tier) {
		return tier
	}
	if domain.NormalizeProviderAPI(prov.API) == domain.ProviderAPIMagpie {
		lowEntry := strings.ToLower(strings.TrimSpace(entry.ID))
		if strings.HasPrefix(lowEntry, "codex/") || strings.HasPrefix(lowEntry, "openai/") {
			return tier
		}
	}
	return domain.TierStandard
}

func resolveDimCustomModel(spec agent.Spec, rawModel string) (sel *modelSelectionWire, startup *startupInputWire, bound string, ctxWin int64) {
	reqTier := domain.EffectiveServiceTier(spec.Thread.ServiceTier, spec.Config.ServiceTier)
	sel, startup, bound, ctxWin, _ = resolveDimCustomModelWithTier(spec, rawModel, reqTier)
	return sel, startup, bound, ctxWin
}

func resolveDimCustomModelWithTier(spec agent.Spec, rawModel string, requestedTier domain.ServiceTier) (sel *modelSelectionWire, startup *startupInputWire, bound string, ctxWin int64, activeTier domain.ServiceTier) {
	q := strings.TrimSpace(rawModel)
	prov, entry, ok := domain.ResolveCustomModel(spec.ModelProviders, "dim", q)
	if !ok {
		return parseModelSelection(q), nil, "", 0, domain.TierStandard
	}
	effAPI, effURL, ok := domain.ResolveMagpieModelEndpointForRuntime(prov, entry, "dim")
	if !ok || effURL == "" {
		return parseModelSelection(q), nil, "", 0, domain.TierStandard
	}
	if effAPI == domain.ProviderAPIAnthropic {
		if low := strings.ToLower(effURL); strings.HasSuffix(low, "/v1/messages") {
			effURL = strings.TrimRight(effURL[:len(effURL)-len("/v1/messages")], "/")
		}
	}
	var apiFormat string
	switch effAPI {
	case domain.ProviderAPIOpenAIResponses:
		apiFormat = "openai-responses"
	case domain.ProviderAPIGoogle:
		apiFormat = "gemini"
	case domain.ProviderAPIAnthropic:
		apiFormat = "anthropic"
	default:
		apiFormat = "openai-compatible"
	}
	apiKey := agent.ResolveAPIKeyRef(prov.APIKey, buildDaemonEnv(spec.Config.Env))
	isMagpie := domain.NormalizeProviderAPI(prov.API) == domain.ProviderAPIMagpie
	if isMagpie {
		apiKey = domain.ResolveMagpieAuthToken(apiKey, "dim")
	}
	var skipHeader string
	if apiKey != "" {
		switch apiFormat {
		case "anthropic":
			skipHeader = "x-api-key"
		case "gemini":
			skipHeader = "x-goog-api-key"
		default:
			skipHeader = "authorization"
		}
	}
	var headers map[string]string
	if len(prov.Headers) > 0 {
		headers = make(map[string]string, len(prov.Headers))
		for k, v := range prov.Headers {
			kk := strings.TrimSpace(k)
			vv := strings.TrimSpace(v)
			if kk == "" || (skipHeader != "" && strings.EqualFold(kk, skipHeader)) {
				continue
			}
			headers[kk] = vv
		}
		if len(headers) == 0 {
			headers = nil
		}
	}
	activeTier = resolveDimCustomServiceTier(prov, entry, effAPI, requestedTier)
	if wireTier := domain.CodexWireServiceTier(activeTier); wireTier != "" &&
		strings.TrimSpace(spec.ProxyBaseURL) != "" && strings.TrimSpace(spec.ProxyToken) != "" {
		effURL = strings.TrimRight(strings.TrimSpace(spec.ProxyBaseURL), "/") + "/_vortex/dim-tier/" + prov.ID + "/" + wireTier
		if headers == nil {
			headers = make(map[string]string, 1)
		}
		headers["X-Vortex-Proxy-Token"] = strings.TrimSpace(spec.ProxyToken)
	} else if activeTier != domain.TierStandard && (strings.TrimSpace(spec.ProxyBaseURL) == "" || strings.TrimSpace(spec.ProxyToken) == "") {
		activeTier = domain.TierStandard
	}
	conn := &startupConnectionWire{
		APIFormat: apiFormat,
		BaseURL:   effURL,
		APIKey:    apiKey,
		Headers:   headers,
	}
	st := &startupInputWire{Connection: conn}
	if entry.ContextWindow > 0 {
		st.ContextWindow = uint64(entry.ContextWindow)
	}
	if entry.MaxTokens > 0 {
		st.MaxOutputTokens = uint64(entry.MaxTokens)
	}
	// Dim forbids pairing startup.connection with an explicit model.provider.
	return &modelSelectionWire{ModelID: entry.ID}, st, domain.CustomModelQualifiedID(prov.ID, entry.ID), entry.ContextWindow, activeTier
}

func (t *dimTurn) buildUserContent(ctx context.Context, prompt string) ([]contentBlockWire, error) {
	var blocks []contentBlockWire
	var nonImage []domain.Attachment
	for _, att := range t.spec.Run.Attachments {
		if att.ImageMIME() == "" {
			nonImage = append(nonImage, att)
			continue
		}
		var res attachmentImportResult
		err := t.rpc.Call(ctx, "attachment.import", attachmentImportParams{
			SessionID: t.sessionID,
			Name:      firstNonEmpty(strings.TrimSpace(att.Name), filepath.Base(att.Path)),
			Path:      att.Path,
			Image:     true,
		}, &res)
		if err == nil && res.Image != nil {
			blocks = append(blocks, contentBlockWire{
				Type:   "image",
				Source: res.Image,
			})
		} else {
			nonImage = append(nonImage, att)
		}
	}
	text := agent.AppendAttachmentPaths(prompt, nonImage)
	if text != "" {
		blocks = append([]contentBlockWire{{Type: "text", Text: text}}, blocks...)
	}
	return blocks, nil
}

func (t *dimTurn) runCompact(ctx context.Context) agent.Outcome {
	t.seq++
	id := fmt.Sprintf("dim-compact-%d", t.seq)
	_ = t.sink.Update(agent.Update{
		ID:     id,
		Kind:   "event",
		Title:  "compaction",
		Text:   marshalJSONString(map[string]any{"status": "running", "message": "Compacting conversation context..."}),
		Status: "inProgress",
	})
	var res struct {
		Status string `json:"status"`
		Reason string `json:"reason,omitempty"`
	}
	err := t.rpc.Call(ctx, "session.context.compact", map[string]any{
		"sessionId": t.sessionID,
		"branchId":  t.branchID,
	}, &res)
	if err != nil {
		_ = t.sink.Update(agent.Update{
			ID:     id,
			Kind:   "event",
			Title:  "compaction",
			Text:   marshalJSONString(map[string]any{"status": "failed", "message": err.Error()}),
			Status: "failed",
		})
		return agent.Result(domain.Failed, err.Error())
	}
	msg := "Context compaction completed."
	if strings.EqualFold(res.Status, "skipped") && res.Reason != "" {
		msg = "Compaction skipped: " + res.Reason
	}
	_ = t.sink.Update(agent.Update{
		ID:     id,
		Kind:   "event",
		Title:  "compaction",
		Text:   marshalJSONString(map[string]any{"status": res.Status, "message": msg}),
		Status: "completed",
	})
	return agent.Result(domain.Completed, "")
}

func (t *dimTurn) loop(ctx context.Context, controls <-chan agent.Control, events <-chan rpcNotification) (agent.Outcome, bool) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()

	var (
		stopAfter <-chan time.Time
		steerWait <-chan time.Time
		steerT    *time.Timer
	)
	stopSteerWait := func() {
		if steerT != nil {
			steerT.Stop()
			steerT = nil
		}
		steerWait = nil
	}
	defer stopSteerWait()

	for {
		if t.turnEnded && len(t.pendingSteers) == 0 {
			return t.finalizeOutcome(), t.shouldRetry()
		}

		select {
		case <-ctx.Done():
			stopCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_ = t.rpc.Call(stopCtx, "session.stop", sessionStopParams{
				SessionID: t.sessionID,
				BranchID:  t.branchID,
				Reason:    "context_cancelled",
			}, nil)
			cancel()
			t.finishAll("interrupted")
			return agent.StoppedOutcome(ctx), false

		case <-t.rpc.Closed():
			t.finishAll("failed")
			if t.cancelling {
				return agent.Result(domain.Interrupted, "Dim session interrupted."), false
			}
			detail := "dim daemon connection closed"
			if err := t.rpc.CloseErr(); err != nil {
				detail = err.Error()
			}
			return agent.Result(domain.Failed, detail), agent.IsTransientRetryableError(detail)

		case ctrl := <-controls:
			switch ctrl.Kind {
			case "cancel":
				if !t.cancelling {
					t.cancelling = true
					stopAfter = time.After(8 * time.Second)
					go t.sendCancel()
				}
			case "approval":
				t.handleApprovalDecision(ctrl.ID, ctrl.Decision)
			case "steer":
				t.handleSteer(ctx, ctrl.Text)
			}

		case <-stopAfter:
			t.finishAll("interrupted")
			return agent.Result(domain.Interrupted, "Dim did not confirm turn stop before timeout."), false

		case <-steerWait:
			clear(t.pendingSteers)
			return t.finalizeOutcome(), t.shouldRetry()

		case now := <-ticker.C:
			if t.speed.ShouldEmit(now) {
				t.emitLiveUsage(now, false)
			}

		case n := <-events:
			t.handleNotification(ctx, n)
			if t.turnEnded {
				if len(t.pendingSteers) == 0 {
					return t.finalizeOutcome(), t.shouldRetry()
				}
				if steerT == nil {
					steerT = time.NewTimer(150 * time.Millisecond)
					steerWait = steerT.C
				}
			} else if len(t.pendingSteers) == 0 {
				stopSteerWait()
			}
		}
	}
}

func (t *dimTurn) sendCancel() {
	cctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if t.pendingInputID != "" && t.rpc.HasFeature("session.input.withdraw") {
		_ = t.rpc.Call(cctx, "session.input.withdraw", map[string]any{
			"sessionId": t.sessionID,
			"branchId":  t.branchID,
			"inputId":   t.pendingInputID,
		}, nil)
	}
	_ = t.rpc.Call(cctx, "session.stop", sessionStopParams{
		SessionID: t.sessionID,
		BranchID:  t.branchID,
		Reason:    "cancelled",
	}, nil)
}

func (t *dimTurn) handleSteer(ctx context.Context, text string) {
	text = strings.TrimSpace(text)
	if text == "" {
		return
	}
	subID, err := newUUIDv4()
	if err != nil {
		return
	}
	callCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var subRes sessionSubmitResult
	if err := t.rpc.Call(callCtx, "session.submit", sessionSubmitParams{
		SessionID:    t.sessionID,
		SubmissionID: subID,
		BranchID:     t.branchID,
		User:         &userInputWire{Content: []contentBlockWire{{Type: "text", Text: text}}},
		Mode:         "steer",
	}, &subRes); err == nil && subRes.Event.ID != "" {
		t.pendingSteers[subRes.Event.ID] = true
		t.turnEnded = false
	}
}

func (t *dimTurn) handleApprovalDecision(id, decision string) {
	if q, ok := t.pendingQuestions[id]; ok {
		delete(t.pendingQuestions, id)
		params := buildQuestionRespondParams(t.sessionID, q.branchID, q.requestID, q.callID, q.questions, decision)
		cctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		_ = t.rpc.Call(cctx, "session.question.respond", params, nil)
		cancel()
		_ = t.sink.ApprovalResolved(id, "resolved")
		t.speed.ResumeGeneration(time.Now())
		return
	}
	if branchID, ok := t.pendingApprovals[id]; ok {
		delete(t.pendingApprovals, id)
		dimDec := mapApprovalDecision(decision)
		cctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		_ = t.rpc.Call(cctx, "approval.respond", approvalRespondParams{
			SessionID: t.sessionID,
			BranchID:  branchID,
			RequestID: id,
			Decision:  dimDec,
		}, nil)
		cancel()
		_ = t.sink.ApprovalResolved(id, "resolved")
		t.speed.ResumeGeneration(time.Now())
	}
}

func (t *dimTurn) handleNotification(ctx context.Context, n rpcNotification) {
	switch n.Method {
	case "session.model.progress":
		var p modelProgressNoticeWire
		if json.Unmarshal(n.Params, &p) == nil {
			t.onModelProgress(p)
		}
	case "session.event":
		var notice sessionEventNoticeWire
		if json.Unmarshal(n.Params, &notice) == nil {
			t.onTimelineEvent(ctx, notice.BranchID, notice.Event)
		}
	case "approval.request":
		var req approvalRequestNoticeWire
		if json.Unmarshal(n.Params, &req) == nil {
			t.onApprovalRequest(req)
		}
	case "approval.cancelled", "approval.resolved":
		var resolved approvalResolvedNoticeWire
		if json.Unmarshal(n.Params, &resolved) == nil && resolved.RequestID != "" {
			if _, ok := t.pendingApprovals[resolved.RequestID]; ok {
				delete(t.pendingApprovals, resolved.RequestID)
				_ = t.sink.ApprovalResolved(resolved.RequestID, "resolved")
			}
		}
	case "session.context.usage":
		var cu contextUsageWire
		if json.Unmarshal(n.Params, &cu) == nil {
			t.applyContextUsage(cu)
		}
	case "session.notice":
		var sn sessionNoticeWire
		if json.Unmarshal(n.Params, &sn) == nil {
			if sn.Kind == "context.usage" || strings.Contains(sn.Kind, "usage") {
				var cu contextUsageWire
				if json.Unmarshal(sn.Data, &cu) == nil && cu.ContextWindow > 0 {
					t.applyContextUsage(cu)
				}
			}
		}
	case "session.closed":
		var closed sessionClosedNoticeWire
		_ = json.Unmarshal(n.Params, &closed)
		if !t.turnEnded {
			t.turnEnded = true
			if t.cancelling {
				t.turnEndStatus = "cancelled"
			} else {
				t.turnEndStatus = "failed"
				t.turnEndReason = firstNonEmpty(closed.Reason, "session closed")
			}
		}
	}
}

func (t *dimTurn) onModelProgress(p modelProgressNoticeWire) {
	reqKey := firstNonEmpty(p.RequestID, "default")
	now := time.Now()
	if p.Thinking != "" || p.ThinkingOffset > 0 {
		st := t.streamState(t.thinkingStreams, reqKey)
		if delta := st.applyProgress(p.ThinkingOffset, p.Thinking); delta != "" {
			t.emitStreamDelta("reasoning", delta)
			t.speed.RecordDelta(now, delta)
		}
	}
	if p.Text != "" || p.TextOffset > 0 {
		st := t.streamState(t.textStreams, reqKey)
		if delta := st.applyProgress(p.TextOffset, p.Text); delta != "" {
			t.emitStreamDelta("assistant", delta)
			t.speed.RecordDelta(now, delta)
		}
	}
	if p.Retry != nil && p.Retry.Attempt > 0 {
		_ = t.sink.Update(agent.Update{
			ID:     fmt.Sprintf("dim-retry-%s-%d", reqKey, p.Retry.Attempt),
			Kind:   "event",
			Title:  "retry",
			Text:   marshalJSONString(map[string]any{"attempt": p.Retry.Attempt, "maxAttempts": p.Retry.MaxAttempts, "message": p.Retry.Reason}),
			Status: "inProgress",
		})
	}
	if t.speed.ShouldEmit(now) {
		t.emitLiveUsage(now, false)
	}
}

func (t *dimTurn) onTimelineEvent(ctx context.Context, branchID string, ev rawEventWire) {
	if ev.ParentCallID != "" {
		// Child delegation events belong to sub-timeline batches rather than primary assistant output.
		return
	}
	if branchID == "" {
		branchID = firstNonEmpty(t.branchID, "main")
	}
	eventType := ev.Type + "/" + ev.Name
	now := time.Now()

	switch eventType {
	case "turn/start":
		var d turnStartDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.TurnID != "" {
			t.activeTurnID = d.TurnID
			_ = t.sink.Started(d.TurnID)
			t.speed.ResumeGeneration(now)
		}
	case "input/consumed":
		var d inputConsumedDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			if d.InputID == t.pendingInputID {
				t.pendingInputID = ""
			}
			delete(t.pendingSteers, d.InputID)
		}
	case "input/deleted":
		var d inputDeletedDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			if d.InputID == t.pendingInputID {
				t.pendingInputID = ""
			}
			delete(t.pendingSteers, d.InputID)
		}
	case "step/model-start":
		t.speed.ResumeGeneration(now)
	case "step/thinking":
		var d deltaDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			st := t.streamState(t.thinkingStreams, firstNonEmpty(d.RequestID, "default"))
			if missing := st.applyCommitted(d.Delta); missing != "" {
				t.emitStreamDelta("reasoning", missing)
				t.speed.RecordDelta(now, missing)
			}
		}
	case "step/text":
		var d deltaDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			st := t.streamState(t.textStreams, firstNonEmpty(d.RequestID, "default"))
			if missing := st.applyCommitted(d.Delta); missing != "" {
				t.emitStreamDelta("assistant", missing)
				t.speed.RecordDelta(now, missing)
			}
		}
	case "step/tool-use-start":
		var d toolUseStartDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.CallID != "" {
			t.finishOpenBlock("completed")
			st := t.ensureTool(d.CallID, d.Name)
			t.emitTool(st)
		}
	case "step/tool-use":
		var d toolUseDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.Call.ID != "" {
			t.finishOpenBlock("completed")
			st := t.ensureTool(d.Call.ID, d.Call.Name)
			if len(d.Call.Input) > 0 {
				st.input = compactAnyJSON(d.Call.Input)
			}
			t.emitTool(st)
		}
	case "step/tool-call":
		var d toolCallDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			t.finishOpenBlock("completed")
			for _, call := range d.Calls {
				st := t.ensureTool(call.ID, call.Name)
				if len(call.Input) > 0 {
					st.input = compactAnyJSON(call.Input)
				}
				t.emitTool(st)
				if call.Name == "ask_user" {
					t.onAskUserToolCall(branchID, d.RequestID, call)
				}
			}
		}
	case "step/tool-start":
		var d toolStartDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.CallID != "" {
			st := t.ensureTool(d.CallID, "")
			st.status = "inProgress"
			t.emitTool(st)
		}
	case "step/tool-completed":
		var d toolCompletedDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.CallID != "" {
			t.resolveQuestionForCall(d.RequestID, d.CallID)
			t.finishToolCall(d.CallID, "", d.Result)
		}
	case "step/tool-result":
		var d toolResultDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			for _, item := range d.Results {
				t.resolveQuestionForCall(d.RequestID, item.CallID)
				t.finishToolCall(item.CallID, "", item.Result)
			}
		}
	case "step/model-output-end":
		var d modelOutputEndDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			t.finishOpenBlock("completed")
			t.speed.PauseGeneration(now)
			if d.Status == "failed" {
				t.lastError = formatDimModelFailure(d)
			} else if d.Status == "cancelled" && d.Reason != "" {
				t.lastError = d.Reason
			}
		}
	case "model/usage":
		var d modelUsageDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			t.onModelUsage(ctx, d.Usage)
		}
	case "context/compaction-start":
		var d compactionStartDataWire
		_ = json.Unmarshal(ev.Data, &d)
		t.finishOpenBlock("completed")
		_ = t.sink.Update(agent.Update{
			ID:     "dim-compact-" + firstNonEmpty(t.activeTurnID, "turn"),
			Kind:   "event",
			Title:  "compaction",
			Text:   marshalJSONString(map[string]any{"trigger": d.Trigger, "strategy": d.Strategy}),
			Status: "inProgress",
		})
	case "context/compaction":
		var d compactionDataWire
		_ = json.Unmarshal(ev.Data, &d)
		status := "completed"
		if d.Status == "failed" {
			status = "failed"
		} else if d.Status == "cancelled" {
			status = "interrupted"
		}
		_ = t.sink.Update(agent.Update{
			ID:     "dim-compact-" + firstNonEmpty(t.activeTurnID, "turn"),
			Kind:   "event",
			Title:  "compaction",
			Text:   marshalJSONString(map[string]any{"status": d.Status, "reason": d.Reason, "error": d.Error}),
			Status: status,
		})
	case "turn/end":
		var d turnEndDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			t.turnEnded = true
			t.turnEndStatus = d.Status
			t.turnEndReason = firstNonEmpty(d.Error, d.Reason)
			t.finishAll(mapTurnStatusToUpdateStatus(d.Status))
		}
	}
}

func (t *dimTurn) onAskUserToolCall(branchID, requestID string, call toolCallWire) {
	qs, ok := parseDimQuestions(call.Input)
	if !ok {
		return
	}
	summary, err := buildVortexAskUserSummary(qs)
	if err != nil {
		return
	}
	qID := requestID + ":" + call.ID
	t.pendingQuestions[qID] = pendingQuestionEntry{
		branchID:  branchID,
		requestID: requestID,
		callID:    call.ID,
		questions: qs,
	}
	t.speed.PauseGeneration(time.Now())
	digest := domain.Digest([]byte(qID + ":" + summary))
	if len(digest) > 16 {
		digest = digest[:16]
	}
	_ = t.sink.Approval(agent.ApprovalRequest{
		ID:        qID,
		ItemID:    call.ID,
		Method:    "item/tool/requestUserInput",
		Summary:   summary,
		Digest:    digest,
		ExpiresAt: time.Now().Add(approvalTTL),
	})
}

func (t *dimTurn) resolveQuestionForCall(requestID, callID string) {
	qID := requestID + ":" + callID
	if _, ok := t.pendingQuestions[qID]; ok {
		delete(t.pendingQuestions, qID)
		_ = t.sink.ApprovalResolved(qID, "resolved")
		return
	}
	for id, entry := range t.pendingQuestions {
		if entry.callID == callID && (requestID == "" || entry.requestID == requestID) {
			delete(t.pendingQuestions, id)
			_ = t.sink.ApprovalResolved(id, "resolved")
		}
	}
}

func (t *dimTurn) onApprovalRequest(req approvalRequestNoticeWire) {
	branchID := firstNonEmpty(req.BranchID, t.branchID, "main")
	t.pendingApprovals[req.RequestID] = branchID
	t.speed.PauseGeneration(time.Now())
	summary := req.Reason
	if summary == "" && len(req.Call.Input) > 0 {
		summary = compactAnyJSON(req.Call.Input)
	}
	if summary == "" {
		summary = req.Call.Name
	}
	digest := domain.Digest([]byte(req.RequestID + ":" + req.Call.Name + ":" + summary))
	if len(digest) > 16 {
		digest = digest[:16]
	}
	_ = t.sink.Approval(agent.ApprovalRequest{
		ID:        req.RequestID,
		ItemID:    req.RequestID,
		Method:    "dim/approval/" + firstNonEmpty(req.Call.Name, "tool"),
		Summary:   summary,
		Digest:    digest,
		ExpiresAt: time.Now().Add(approvalTTL),
	})
}

func (t *dimTurn) finishToolCall(callID, callName string, res toolResultWire) {
	st := t.ensureTool(callID, callName)
	txt := extractDimToolOutput(res)
	if txt != "" {
		st.output = txt
	}
	var exitCode *int
	for _, eff := range res.Effects {
		if eff.Kind == "commandRun" && eff.ExitCode != nil {
			code := *eff.ExitCode
			exitCode = &code
			break
		}
	}
	failed := (res.IsError != nil && *res.IsError) || (exitCode != nil && *exitCode != 0)
	if failed {
		st.status = "failed"
		if exitCode == nil {
			one := 1
			exitCode = &one
		}
	} else {
		st.status = "completed"
		if exitCode == nil {
			zero := 0
			exitCode = &zero
		}
	}
	st.exitCode = exitCode
	t.emitTool(st)
}

func (t *dimTurn) onModelUsage(ctx context.Context, u usageWire) {
	now := time.Now()
	inTok := int64(u.PromptTokens)
	outTok := int64(u.CompletionTokens)
	totalTok := int64(u.TotalTokens)
	var cacheRead, cacheWrite int64
	cacheKnown := u.CacheReadTokens != nil || u.CacheWriteTokens != nil
	if u.CacheReadTokens != nil {
		cacheRead = int64(*u.CacheReadTokens)
	}
	if u.CacheWriteTokens != nil {
		cacheWrite = int64(*u.CacheWriteTokens)
	}
	if totalTok == 0 {
		totalTok = inTok + outTok
	}

	stepMetrics := domain.UsageMetrics{
		InputTokens:      inTok,
		OutputTokens:     outTok,
		CacheReadTokens:  cacheRead,
		CacheWriteTokens: cacheWrite,
		CacheKnown:       cacheKnown,
		TotalTokens:      totalTok,
		ContextTokens:    inTok + cacheRead + cacheWrite,
		ContextWindow:    t.ctxWindow,
		ServiceTier:      string(t.spec.Thread.ServiceTier),
	}

	// Best-effort query of Dim's computed branch context occupancy.
	cctx, cancel := context.WithTimeout(ctx, time.Second)
	var cu contextUsageWire
	if err := t.rpc.Call(cctx, "session.context.usage", map[string]any{
		"sessionId": t.sessionID,
		"branchId":  t.branchID,
	}, &cu); err == nil && cu.ContextWindow > 0 {
		t.applyContextUsage(cu)
		if cu.EstimatedInputTokens > 0 {
			stepMetrics.ContextTokens = int64(cu.EstimatedInputTokens)
		}
		if cu.ContextWindow > 0 {
			stepMetrics.ContextWindow = int64(cu.ContextWindow)
		}
	}
	cancel()

	t.usageTotal.InputTokens += stepMetrics.InputTokens
	t.usageTotal.OutputTokens += stepMetrics.OutputTokens
	t.usageTotal.CacheReadTokens += stepMetrics.CacheReadTokens
	t.usageTotal.CacheWriteTokens += stepMetrics.CacheWriteTokens
	t.usageTotal.TotalTokens += stepMetrics.TotalTokens
	if cacheKnown {
		t.usageTotal.CacheKnown = true
	}
	if stepMetrics.ContextTokens > 0 {
		t.usageTotal.ContextTokens = stepMetrics.ContextTokens
	}
	if stepMetrics.ContextWindow > 0 {
		t.usageTotal.ContextWindow = stepMetrics.ContextWindow
	}
	t.lastStepUsage = stepMetrics
	t.hasUsage = true

	t.speed.RecordExactUsageSample(now, stepMetrics, t.usageTotal)
	t.emitLiveUsage(now, false)
}

func (t *dimTurn) applyContextUsage(cu contextUsageWire) {
	if cu.ContextWindow > 0 {
		t.ctxWindow = int64(cu.ContextWindow)
		t.usageTotal.ContextWindow = int64(cu.ContextWindow)
	}
	if cu.EstimatedInputTokens > 0 {
		t.usageTotal.ContextTokens = int64(cu.EstimatedInputTokens)
	}
}

func (t *dimTurn) emitLiveUsage(now time.Time, final bool) {
	snap := t.speed.Snapshot(now)
	if snap.TotalTokens == 0 && !t.hasUsage && !final {
		return
	}
	if t.ctxWindow > 0 && snap.ContextWindow == 0 {
		snap.ContextWindow = t.ctxWindow
	}
	if t.usageTotal.ContextTokens > 0 && snap.ContextTokens == 0 {
		snap.ContextTokens = t.usageTotal.ContextTokens
	}
	status := "inProgress"
	if final {
		status = "completed"
	}
	t.speed.MarkEmitted(now, snap)
	t.lastUsageAt = now
	_ = t.sink.Update(agent.Update{
		ID:     "usage",
		Kind:   "usage",
		Text:   domain.MarshalUsage(snap),
		Status: status,
	})
}

func (t *dimTurn) streamState(m map[string]*blockStreamState, reqID string) *blockStreamState {
	st := m[reqID]
	if st == nil {
		st = &blockStreamState{}
		m[reqID] = st
	}
	return st
}

func (t *dimTurn) emitStreamDelta(kind, chunk string) {
	if chunk == "" {
		return
	}
	if t.openKind != kind || t.openID == "" {
		t.finishOpenBlock("completed")
		t.seq++
		prefix := "msg"
		if kind == "reasoning" {
			prefix = "think"
		}
		t.openKind = kind
		t.openID = fmt.Sprintf("dim-%s-%d", prefix, t.seq)
	}
	title := "Assistant"
	if kind == "reasoning" {
		title = "Thinking"
	}
	_ = t.sink.Update(agent.Update{
		ID:     t.openID,
		Kind:   kind,
		Title:  title,
		Text:   chunk,
		Status: "inProgress",
		Append: true,
	})
}

func (t *dimTurn) finishOpenBlock(status string) {
	if t.openID == "" {
		return
	}
	title := "Assistant"
	if t.openKind == "reasoning" {
		title = "Thinking"
	}
	_ = t.sink.Update(agent.Update{
		ID:     t.openID,
		Kind:   t.openKind,
		Title:  title,
		Status: status,
	})
	t.openKind = ""
	t.openID = ""
}

func (t *dimTurn) ensureTool(id, name string) *dimToolState {
	st := t.tools[id]
	if st == nil {
		st = &dimToolState{id: id, name: name, status: "inProgress"}
		t.tools[id] = st
	} else if st.name == "" && name != "" {
		st.name = name
	}
	return st
}

func (t *dimTurn) emitTool(st *dimToolState) {
	now := time.Now()
	if st.status == "inProgress" {
		t.speed.PauseGeneration(now)
	} else {
		t.speed.ResumeGeneration(now)
	}
	parts := make([]string, 0, 2)
	if st.input != "" {
		parts = append(parts, st.input)
	}
	if st.output != "" {
		parts = append(parts, st.output)
	}
	_ = t.sink.Update(agent.Update{
		ID:       "tool-" + st.id,
		Kind:     "tool",
		Title:    firstNonEmpty(st.name, "tool"),
		Text:     strings.Join(parts, "\n"),
		Status:   st.status,
		ExitCode: st.exitCode,
	})
	st.dispatched = true
}

func (t *dimTurn) finishAll(status string) {
	t.finishOpenBlock(status)
	for _, st := range t.tools {
		if st.status == "inProgress" {
			st.status = status
			t.emitTool(st)
		}
	}
	t.emitLiveUsage(time.Now(), true)
}

func (t *dimTurn) finalizeOutcome() agent.Outcome {
	switch t.turnEndStatus {
	case "cancelled":
		return agent.Result(domain.Interrupted, firstNonEmpty(t.turnEndReason, "DimAgent turn interrupted."))
	case "failed":
		msg := firstNonEmpty(t.turnEndReason, t.lastError, "DimAgent turn failed.")
		return agent.Result(domain.Failed, msg)
	default:
		if t.lastError != "" {
			return agent.Result(domain.Failed, t.lastError)
		}
		return agent.Result(domain.Completed, "")
	}
}

func (t *dimTurn) shouldRetry() bool {
	if t.cancelling || t.turnEndStatus != "failed" {
		return false
	}
	return agent.IsTransientRetryableError(firstNonEmpty(t.turnEndReason, t.lastError))
}

func extractDimToolOutput(res toolResultWire) string {
	if len(res.Content) > 0 {
		var text string
		if json.Unmarshal(res.Content, &text) == nil && text != "" {
			return text
		}
		var blocks []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(res.Content, &blocks) == nil && len(blocks) > 0 {
			var parts []string
			for _, b := range blocks {
				if b.Text != "" {
					parts = append(parts, b.Text)
				}
			}
			if len(parts) > 0 {
				return strings.Join(parts, "\n")
			}
		}
	}
	if len(res.StructuredContent) > 0 {
		return compactAnyJSON(res.StructuredContent)
	}
	var paths []string
	for _, eff := range res.Effects {
		if eff.Kind == "fileWritten" && eff.Path != "" {
			paths = append(paths, "wrote "+eff.Path)
		}
	}
	return strings.Join(paths, "\n")
}

func formatDimModelFailure(d modelOutputEndDataWire) string {
	if d.Presentation != nil {
		if d.Presentation.ServerMessage != "" {
			return d.Presentation.ServerMessage
		}
		if d.Presentation.Reason != "" {
			return d.Presentation.Reason
		}
	}
	if d.Failure != nil && d.Failure.Reason != "" {
		return d.Failure.Reason
	}
	return firstNonEmpty(d.Error, d.Reason, "Dim model request failed")
}

func mapPermissionPreset(role string, mode domain.PermissionMode) string {
	switch strings.ToLower(strings.TrimSpace(role)) {
	case "title", "reviewer", "subagent-readonly":
		return "read-only"
	}
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeApprovalRequired:
		return "read-only"
	case domain.ModeFullAccess:
		return "full-access"
	default:
		return "workspace-write"
	}
}

func mapEffortValue(e domain.EffortLevel) string {
	switch domain.NormalizeEffortLevel(e) {
	case domain.EffortUltra:
		return "max"
	case domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax:
		return string(e)
	default:
		return ""
	}
}

func parseModelSelection(model string) *modelSelectionWire {
	model = strings.TrimSpace(model)
	if model == "" {
		return nil
	}
	if prov, id, ok := strings.Cut(model, "/"); ok && prov != "" && id != "" {
		return &modelSelectionWire{
			Provider: prov,
			ModelID:  id,
		}
	}
	return &modelSelectionWire{ModelID: model}
}

func joinModelID(m modelIDWire) string {
	if m.ProviderID != "" && m.ModelID != "" {
		return m.ProviderID + "/" + m.ModelID
	}
	return m.ModelID
}

func mapApprovalDecision(decision string) string {
	switch strings.ToLower(strings.TrimSpace(decision)) {
	case "allow", "approve", "approved", "allow_once", "allow_always", "accept", "yes":
		return "allow"
	default:
		return "deny"
	}
}

func mapTurnStatusToUpdateStatus(status string) string {
	switch status {
	case "failed":
		return "failed"
	case "cancelled":
		return "interrupted"
	default:
		return "completed"
	}
}

func marshalJSONString(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return "{}"
	}
	return string(b)
}

func compactAnyJSON(v any) string {
	if v == nil {
		return ""
	}
	b, err := json.Marshal(v)
	if err != nil {
		return ""
	}
	return string(b)
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
