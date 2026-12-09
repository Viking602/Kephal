package dim

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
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
	id                 string
	name               string
	input              string
	output             string
	status             string
	exitCode           *int
	dispatched         bool
	argumentsCommitted bool
}

type pendingQuestionEntry struct {
	branchID  string
	eventID   string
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
	events           *rpcSubscription
	unsubscribe      func()
	attachedRunning  bool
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
	planToolIDs      map[string]bool
	approvalBranches map[string]string
	pendingQuestions map[string]pendingQuestionEntry
	questionThrough  map[string]uint64
	pendingInputID   string
	pendingSteers    map[string]string
	pendingConsumed  bool
	observedTurnID   string
	activeTurnID     string
	cancelling       bool
	usageTotal       domain.UsageMetrics
	lastStepUsage    domain.UsageMetrics
	hasUsage         bool
	lastError        string
	openRetries      []agent.Update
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
	ctx, stopAttempt := context.WithCancel(ctx)
	defer stopAttempt()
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

	setupCtx, cancelSetup := context.WithCancel(ctx)
	setupDone := make(chan struct{})
	var buffered []agent.Control
	var cancelledPreTurn atomic.Bool
	var ctrlWatchDone chan struct{}
	if controls != nil {
		ctrlWatchDone = make(chan struct{})
		go func() {
			defer close(ctrlWatchDone)
			for {
				select {
				case <-setupDone:
					return
				case <-ctx.Done():
					return
				case ctrl, ok := <-controls:
					if !ok {
						return
					}
					if ctrl.Kind == "cancel" {
						cancelledPreTurn.Store(true)
						cancelSetup()
						continue
					}
					buffered = append(buffered, ctrl)
				}
			}
		}()
	}
	stopSetupWatch := func() <-chan agent.Control {
		close(setupDone)
		if ctrlWatchDone != nil {
			<-ctrlWatchDone
		}
		cancelSetup()
		if len(buffered) == 0 {
			return controls
		}
		merged := make(chan agent.Control, len(buffered)+8)
		for _, c := range buffered {
			merged <- c
		}
		go func() {
			defer close(merged)
			for {
				select {
				case <-ctx.Done():
					return
				case c, ok := <-controls:
					if !ok {
						return
					}
					select {
					case merged <- c:
					case <-ctx.Done():
						return
					}
				}
			}
		}()
		return merged
	}

	connCtx, cancelConn := context.WithTimeout(setupCtx, 45*time.Second)
	rpc, _, err := manager.connect(connCtx, res, profileEnv, endpointOverride)
	cancelConn()
	if err != nil {
		_ = stopSetupWatch()
		if cancelledPreTurn.Load() {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
		}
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
		planToolIDs:      make(map[string]bool),
		approvalBranches: make(map[string]string),
		pendingQuestions: make(map[string]pendingQuestionEntry),
		questionThrough:  make(map[string]uint64),
		pendingSteers:    make(map[string]string),
	}

	defer t.closeSession()
	openCtx, cancelOpen := context.WithTimeout(setupCtx, 45*time.Second)
	err = t.openSession(openCtx)
	cancelOpen()
	if err != nil {
		_ = stopSetupWatch()
		if cancelledPreTurn.Load() {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
		}
		return agent.Result(domain.Failed, err.Error()), agent.IsTransientRetryableError(err.Error())
	}

	if t.ctxWindow <= 0 {
		t.ctxWindow = domain.InferModelContextWindow("dim", t.model)
	}
	_ = sink.Bound(t.sessionID, firstNonEmpty(t.customBoundModel, t.model))

	// Attach turn-scoped MCP servers via Dim's TemporaryMcp lease protocol.
	if spec.Profile != nil && !ephemeral && len(spec.Profile.MCPServers) > 0 {
		detachMCP, mcpErr := attachTemporaryMCP(setupCtx, t.rpc, t.sessionID, spec.Profile.MCPServers, spec.Tools)
		if mcpErr != nil {
			if cancelledPreTurn.Load() {
				_ = stopSetupWatch()
				return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
			}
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

	prompt := strings.TrimSpace(spec.Run.Input)
	if len(spec.Run.Skills) > 0 {
		prompt = agent.FormatSkillsForStreamPrompt("dim", prompt, spec.Run.Skills)
	}
	if strings.HasPrefix(prompt, "/compact") && (prompt == "/compact" || strings.HasPrefix(prompt, "/compact ")) {
		turnControls := stopSetupWatch()
		if cancelledPreTurn.Load() {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
		}
		return t.runCompact(ctx, turnControls), false
	}

	buildCtx, cancelBuild := context.WithTimeout(setupCtx, 30*time.Second)
	content, err := t.buildUserContent(buildCtx, prompt)
	cancelBuild()
	if err != nil {
		_ = stopSetupWatch()
		if cancelledPreTurn.Load() {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
		}
		return agent.Result(domain.Failed, err.Error()), false
	}
	if len(content) == 0 {
		_ = stopSetupWatch()
		return agent.Result(domain.Failed, "empty user input"), false
	}
	if t.attachedRunning {
		t.restoreQuestions(setupCtx)
	}

	subID, err := newUUIDv4()
	if err != nil {
		_ = stopSetupWatch()
		return agent.Result(domain.Failed, err.Error()), false
	}
	var subRes sessionSubmitResult
	subCtx, cancelSub := context.WithTimeout(setupCtx, 30*time.Second)
	err = t.rpc.Call(subCtx, "session.submit", sessionSubmitParams{
		SessionID:    t.sessionID,
		SubmissionID: subID,
		BranchID:     t.branchID,
		User:         &userInputWire{Content: content},
		Mode:         "queue",
	}, &subRes)
	cancelSub()
	if err != nil {
		_ = stopSetupWatch()
		if cancelledPreTurn.Load() || ctx.Err() != nil {
			// The daemon may have received the submit even though the caller
			// canceled before its reply. Stop the branch explicitly.
			return t.interruptSubmittedTurn(), false
		}
		return agent.Result(domain.Failed, "dim session.submit failed: "+err.Error()), agent.IsTransientRetryableError(err.Error())
	}
	t.pendingInputID = subRes.Event.ID

	turnControls := stopSetupWatch()
	if cancelledPreTurn.Load() {
		return t.interruptSubmittedTurn(), false
	}
	return t.loop(ctx, turnControls)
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
		attachRes, err := t.attachSession(ctx, t.spec.Thread.ProviderID)
		if err == nil {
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
	if _, err := t.attachSession(ctx, createRes.SessionID); err != nil {
		t.releaseSession(createRes.SessionID, true)
		return fmt.Errorf("attach new dim session: %w", err)
	}
	if createRes.Model.ModelID != "" {
		t.model = joinModelID(createRes.Model)
	}
	return nil
}

func (t *dimTurn) attachSession(ctx context.Context, sessionID string) (sessionAttachResult, error) {
	// Dim can send replayed approvals immediately after the attach reply.
	events, unsubscribe := t.rpc.Subscribe(sessionID)
	var result sessionAttachResult
	if err := t.rpc.Call(ctx, "session.attach", sessionAttachParams{SessionID: sessionID}, &result); err != nil {
		unsubscribe()
		return result, err
	}
	t.sessionID = sessionID
	t.events = events
	t.unsubscribe = unsubscribe
	t.attachedRunning = result.Running
	if result.DefaultBranch != nil && result.DefaultBranch.BranchID != "" {
		t.branchID = result.DefaultBranch.BranchID
	}
	return result, nil
}

func (t *dimTurn) closeSession() {
	if t.unsubscribe != nil {
		t.unsubscribe()
	}
	t.releaseSession(t.sessionID, t.ephemeral)
}

func (t *dimTurn) releaseSession(sessionID string, remove bool) {
	if sessionID == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if remove {
		_ = t.rpc.Call(ctx, "session.delete", sessionDeleteParams{SessionID: sessionID}, nil)
		return
	}
	_ = t.rpc.Call(ctx, "session.detach", sessionIDParams{SessionID: sessionID}, nil)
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

func resolveDimBridgedCodexModel(spec agent.Spec, rawModel string, requestedTier domain.ServiceTier) (sel *modelSelectionWire, startup *startupInputWire, bound string, ctxWin int64, activeTier domain.ServiceTier, ok bool) {
	q := strings.TrimSpace(rawModel)
	low := strings.ToLower(q)
	var bare string
	switch {
	case strings.HasPrefix(low, "openai-codex/"):
		bare = strings.TrimSpace(q[len("openai-codex/"):])
	case strings.HasPrefix(low, "openai/"):
		bare = strings.TrimSpace(q[len("openai/"):])
	default:
		return nil, nil, "", 0, domain.TierStandard, false
	}
	proxyBase := strings.TrimRight(strings.TrimSpace(spec.ProxyBaseURL), "/")
	proxyToken := strings.TrimSpace(spec.ProxyToken)
	if bare == "" || proxyBase == "" || proxyToken == "" {
		return nil, nil, "", 0, domain.TierStandard, false
	}

	effURL := proxyBase + "/_kephal/codex-responses"
	activeTier = domain.TierStandard
	if requestedTier == domain.TierFast || requestedTier == domain.TierUltrafast {
		if wireTier := domain.CodexWireServiceTier(requestedTier); wireTier != "" {
			effURL = effURL + "/tier/" + wireTier
			activeTier = requestedTier
		}
	}
	ctxWin = domain.InferModelContextWindow("codex", bare)
	st := &startupInputWire{
		Connection: &startupConnectionWire{
			APIFormat: "openai-responses",
			BaseURL:   effURL,
			APIKey:    proxyToken,
			Headers:   map[string]string{"X-Kephal-Proxy-Token": proxyToken},
		},
	}
	if ctxWin > 0 {
		st.ContextWindow = uint64(ctxWin)
	}
	return &modelSelectionWire{ModelID: bare}, st, q, ctxWin, activeTier, true
}

func resolveDimCustomModelWithTier(spec agent.Spec, rawModel string, requestedTier domain.ServiceTier) (sel *modelSelectionWire, startup *startupInputWire, bound string, ctxWin int64, activeTier domain.ServiceTier) {
	q := strings.TrimSpace(rawModel)
	prov, entry, ok := domain.ResolveCustomModel(spec.ModelProviders, "dim", q)
	if !ok {
		if bSel, bStartup, bBound, bCtx, bTier, bridged := resolveDimBridgedCodexModel(spec, q, requestedTier); bridged {
			return bSel, bStartup, bBound, bCtx, bTier
		}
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
	if domain.IsOpenCodeHostURL(effURL) {
		hasHeader := func(target string) bool {
			for k := range headers {
				if strings.EqualFold(k, target) {
					return true
				}
			}
			return false
		}
		if headers == nil {
			headers = make(map[string]string, 2)
		}
		if !hasHeader("x-opencode-session") {
			sid := strings.TrimSpace(spec.Thread.ID)
			if sid == "" {
				sid = strings.TrimSpace(spec.Run.ID)
			}
			if sid != "" {
				headers["x-opencode-session"] = "ses_" + sid
			}
		}
		if !hasHeader("user-agent") {
			headers["User-Agent"] = "Kephal/1.0"
		}
	}
	activeTier = resolveDimCustomServiceTier(prov, entry, effAPI, requestedTier)
	proxyBase := strings.TrimRight(strings.TrimSpace(spec.ProxyBaseURL), "/")
	proxyToken := strings.TrimSpace(spec.ProxyToken)
	useTierProxy := false
	if wireTier := domain.CodexWireServiceTier(activeTier); wireTier != "" && proxyBase != "" && proxyToken != "" {
		effURL = proxyBase + "/_kephal/dim-tier/" + prov.ID + "/" + wireTier
		if headers == nil {
			headers = make(map[string]string, 1)
		}
		headers["X-Kephal-Proxy-Token"] = proxyToken
		useTierProxy = true
	} else if activeTier != domain.TierStandard && (proxyBase == "" || proxyToken == "") {
		activeTier = domain.TierStandard
	}
	if prov.UsesOAuth() && proxyBase != "" && proxyToken != "" {
		if !useTierProxy {
			effURL = proxyBase + "/_kephal/provider/" + prov.ID + "/" + string(effAPI)
		}
		apiKey = proxyToken
		if headers == nil {
			headers = make(map[string]string, 1)
		}
		headers["X-Kephal-Proxy-Token"] = proxyToken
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

func (t *dimTurn) runCompact(ctx context.Context, controls <-chan agent.Control) agent.Outcome {
	t.seq++
	id := fmt.Sprintf("dim-compact-%d", t.seq)
	_ = t.sink.Update(agent.Update{
		ID:     id,
		Kind:   "event",
		Title:  "compaction",
		Text:   marshalJSONString(map[string]any{"status": "running", "message": "Compacting conversation context..."}),
		Status: "inProgress",
	})
	compactCtx, cancelCompact := context.WithTimeout(ctx, 5*time.Minute)
	defer cancelCompact()

	type compactResult struct {
		status string
		reason string
		err    error
	}
	done := make(chan compactResult, 1)
	go func() {
		var res struct {
			Status string `json:"status"`
			Reason string `json:"reason,omitempty"`
		}
		err := t.rpc.Call(compactCtx, "session.context.compact", map[string]any{
			"sessionId": t.sessionID,
			"branchId":  t.branchID,
		}, &res)
		done <- compactResult{status: res.Status, reason: res.Reason, err: err}
	}()

	cancelled := false
	for {
		select {
		case <-ctx.Done():
			return agent.StoppedOutcome(ctx)
		case ctrl, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			switch ctrl.Kind {
			case "cancel":
				if !cancelled {
					cancelled = true
					cancelCompact()
					go func() { _ = t.stopTurn("", "cancelled") }()
				}
			case "steer":
				if ctrl.ID != "" {
					_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "declined"})
				}
			}
		case res := <-done:
			if res.err != nil {
				if cancelled {
					_ = t.sink.Update(agent.Update{
						ID:     id,
						Kind:   "event",
						Title:  "compaction",
						Text:   marshalJSONString(map[string]any{"status": "cancelled", "message": "Compaction interrupted."}),
						Status: "failed",
					})
					return agent.Result(domain.Interrupted, "Dim compaction interrupted.")
				}
				_ = t.sink.Update(agent.Update{
					ID:     id,
					Kind:   "event",
					Title:  "compaction",
					Text:   marshalJSONString(map[string]any{"status": "failed", "message": res.err.Error()}),
					Status: "failed",
				})
				return agent.Result(domain.Failed, res.err.Error())
			}
			msg := "Context compaction completed."
			if strings.EqualFold(res.status, "skipped") && res.reason != "" {
				msg = "Compaction skipped: " + res.reason
			}
			_ = t.sink.Update(agent.Update{
				ID:     id,
				Kind:   "event",
				Title:  "compaction",
				Text:   marshalJSONString(map[string]any{"status": res.status, "message": msg}),
				Status: "completed",
			})
			return agent.Result(domain.Completed, "")
		}
	}
}

func (t *dimTurn) loop(ctx context.Context, controls <-chan agent.Control) (agent.Outcome, bool) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()

	var (
		stopAfter  <-chan time.Time
		stopped    <-chan error
		steerTimer *time.Timer
		steerGrace <-chan time.Time
	)
	stopSteerTimer := func() {
		if steerTimer != nil {
			steerTimer.Stop()
			steerTimer = nil
		}
		steerGrace = nil
	}
	defer stopSteerTimer()

	for {
		if t.turnEnded && len(t.pendingSteers) == 0 && !t.pendingConsumed {
			return t.finalizeOutcome(), t.shouldRetry()
		}
		if t.turnEnded && (len(t.pendingSteers) > 0 || t.pendingConsumed) {
			if steerTimer == nil {
				steerTimer = time.NewTimer(5 * time.Second)
				steerGrace = steerTimer.C
			}
		} else {
			stopSteerTimer()
		}

		select {
		case <-ctx.Done():
			if !t.cancelling {
				_ = t.stopTurn(t.pendingInputID, "context_cancelled")
			}
			t.declinePendingSteers()
			t.finishAll("interrupted")
			return agent.StoppedOutcome(ctx), false

		case <-t.rpc.Closed():
			// The last frame may have ended the turn before the socket closed.
			queueErr := t.drainNotifications(ctx)
			if t.turnEnded && len(t.pendingSteers) == 0 && !t.pendingConsumed {
				return t.finalizeOutcome(), t.shouldRetry()
			}
			t.declinePendingSteers()
			if t.cancelling {
				t.finishAll("interrupted")
				return agent.Result(domain.Interrupted, "Dim session interrupted."), false
			}
			t.finishAll("failed")
			if queueErr != nil {
				return agent.Result(domain.Failed, queueErr.Error()), false
			}
			detail := "dim daemon connection closed"
			if err := t.rpc.CloseErr(); err != nil {
				detail = err.Error()
			}
			return agent.Result(domain.Failed, detail), agent.IsTransientRetryableError(detail)

		case ctrl, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			switch ctrl.Kind {
			case "cancel":
				if !t.cancelling {
					t.cancelling = true
					stopAfter = time.After(8 * time.Second)
					result := make(chan error, 1)
					stopped = result
					inputID := t.pendingInputID
					go func() { result <- t.stopTurn(inputID, "cancelled") }()
				}
			case "approval":
				t.handleApprovalDecision(ctrl.ID, ctrl.Decision)
			case "steer":
				t.handleSteer(ctx, ctrl)
			}

		case <-steerGrace:
			steerTimer = nil
			steerGrace = nil
			t.declinePendingSteers()
			t.pendingConsumed = false
			if t.turnEnded {
				return t.finalizeOutcome(), t.shouldRetry()
			}

		case <-stopAfter:
			t.declinePendingSteers()
			t.finishAll("interrupted")
			return agent.Result(domain.Interrupted, "Dim did not confirm turn stop before timeout."), false

		case err := <-stopped:
			stopped = nil
			if err == nil {
				// The stop reply is a delivery barrier. A withdrawn or idle input
				// can settle without emitting a turn/end for this run.
				_ = t.drainNotifications(ctx)
				if !t.turnEnded || len(t.pendingSteers) > 0 || t.pendingConsumed {
					t.endTurn("cancelled", "Dim session interrupted.")
				}
				t.declinePendingSteers()
				t.pendingConsumed = false
			}

		case now := <-ticker.C:
			if t.speed.ShouldEmit(now) {
				t.emitLiveUsage(now, false)
			}

		case <-t.events.ready:
			n, err := t.events.next()
			if err != nil {
				if !t.cancelling {
					_ = t.stopTurn(t.pendingInputID, "notification_overflow")
				}
				t.declinePendingSteers()
				t.finishAll("failed")
				return agent.Result(domain.Failed, err.Error()), false
			}
			t.handleNotification(ctx, n)
		}
	}
}

func (t *dimTurn) drainNotifications(ctx context.Context) error {
	notices, err := t.events.drain()
	for _, notice := range notices {
		if t.turnEnded && len(t.pendingSteers) == 0 && !t.pendingConsumed {
			break
		}
		t.handleNotification(ctx, notice)
	}
	return err
}

func (t *dimTurn) stopTurn(inputID, reason string) error {
	cctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if inputID != "" {
		var withdraw struct {
			Status string `json:"status"`
		}
		err := t.rpc.Call(cctx, "session.input.withdraw", map[string]any{
			"sessionId": t.sessionID,
			"branchId":  t.branchID,
			"inputId":   inputID,
		}, &withdraw)
		if err == nil && withdraw.Status == "deleted" {
			return nil
		}
	}
	return t.rpc.Call(cctx, "session.stop", sessionStopParams{
		SessionID: t.sessionID,
		BranchID:  t.branchID,
		Reason:    reason,
	}, nil)
}

func (t *dimTurn) interruptSubmittedTurn() agent.Outcome {
	if err := t.stopTurn(t.pendingInputID, "cancelled"); err != nil {
		return agent.Result(domain.Interrupted, "Dim session stop could not be confirmed: "+err.Error())
	}
	return agent.Result(domain.Interrupted, "Dim session interrupted.")
}

func (t *dimTurn) declinePendingSteers() {
	for inputID, ctrlID := range t.pendingSteers {
		if ctrlID != "" {
			_ = t.sink.Update(agent.Update{ID: ctrlID, Kind: "steer", Status: "declined"})
		}
		delete(t.pendingSteers, inputID)
	}
}

func (t *dimTurn) handleSteer(ctx context.Context, ctrl agent.Control) {
	text := strings.TrimSpace(ctrl.Text)
	if t.cancelling || text == "" {
		if ctrl.ID != "" {
			_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "declined"})
		}
		return
	}
	subID, err := newUUIDv4()
	if err != nil {
		if ctrl.ID != "" {
			_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "declined"})
		}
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
	}, &subRes); err != nil {
		if ctrl.ID != "" {
			_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "declined"})
		}
		return
	}
	if subRes.Event.ID != "" {
		t.pendingSteers[subRes.Event.ID] = ctrl.ID
	}
	if ctrl.ID != "" {
		_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "acknowledged"})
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
	if branchID := t.approvalBranches[id]; branchID != "" {
		dimDec := mapApprovalDecision(decision)
		cctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		_ = t.rpc.Call(cctx, "approval.respond", approvalRespondParams{
			SessionID: t.sessionID,
			BranchID:  branchID,
			RequestID: id,
			Decision:  dimDec,
		}, nil)
		cancel()
		t.resolveApproval(id, "resolved")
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
		if json.Unmarshal(n.Params, &resolved) == nil {
			state := "resolved"
			if n.Method == "approval.cancelled" {
				state = "expired"
			}
			t.resolveApproval(resolved.RequestID, state)
		}
	case "session.context.usage":
		var cu contextUsageWire
		if json.Unmarshal(n.Params, &cu) == nil {
			t.applyContextUsage(cu)
		}
	case "session.notice":
		var sn sessionNoticeWire
		if json.Unmarshal(n.Params, &sn) == nil {
			switch {
			case sn.Source == "Collaboration" && sn.Kind == "memberApprovalEnded":
				var ended struct {
					ApprovalID string `json:"approvalId"`
				}
				if json.Unmarshal(sn.Data, &ended) == nil {
					t.resolveApproval(ended.ApprovalID, "expired")
				}
			case sn.Kind == "context.usage" || strings.Contains(sn.Kind, "usage"):
				var cu contextUsageWire
				if json.Unmarshal(sn.Data, &cu) == nil && cu.ContextWindow > 0 {
					t.applyContextUsage(cu)
				}
			}
		}
	case "session.closed":
		var closed sessionClosedNoticeWire
		_ = json.Unmarshal(n.Params, &closed)
		t.endSession(firstNonEmpty(closed.Reason, "Dim session closed."))
	}
}

func (t *dimTurn) onModelProgress(p modelProgressNoticeWire) {
	if !t.isActiveTurn() || (p.BranchID != "" && p.BranchID != t.branchID) || (p.TurnID != "" && p.TurnID != t.activeTurnID) {
		return
	}
	reqKey := firstNonEmpty(p.RequestID, "default")
	now := time.Now()
	if p.Thinking != "" || p.ThinkingOffset > 0 {
		st := t.streamState(t.thinkingStreams, reqKey)
		if delta := st.applyProgress(p.ThinkingOffset, p.Thinking); delta != "" {
			t.settleOpenRetries("completed")
			t.emitStreamDelta("reasoning", delta)
			t.speed.RecordDelta(now, delta)
		}
	}
	if p.Text != "" || p.TextOffset > 0 {
		st := t.streamState(t.textStreams, reqKey)
		if delta := st.applyProgress(p.TextOffset, p.Text); delta != "" {
			t.settleOpenRetries("completed")
			t.emitStreamDelta("assistant", delta)
			t.speed.RecordDelta(now, delta)
		}
	}
	for _, progress := range p.Tools {
		if progress.CallID == "" {
			continue
		}
		if t.isPlanTool(progress.CallID, progress.Name) {
			t.planToolIDs[progress.CallID] = true
			if strings.TrimSpace(progress.Arguments) != "" {
				t.settleOpenRetries("completed")
				t.tryEmitPlanFromRaw(json.RawMessage(progress.Arguments))
			}
			continue
		}
		tool := t.ensureTool(progress.CallID, progress.Name)
		if tool.argumentsCommitted || tool.status != "inProgress" || (tool.dispatched && tool.input == progress.Arguments) {
			continue
		}
		t.settleOpenRetries("completed")
		t.finishOpenBlock("completed")
		tool.input = progress.Arguments
		t.emitTool(tool)
	}
	if p.Retry != nil && p.Retry.Attempt > 0 {
		t.recordOpenRetry(
			fmt.Sprintf("dim-retry-%s-%d", reqKey, p.Retry.Attempt),
			marshalJSONString(map[string]any{"attempt": p.Retry.Attempt, "maxAttempts": p.Retry.MaxAttempts, "message": p.Retry.Reason}),
		)
	}
	if t.speed.ShouldEmit(now) {
		t.emitLiveUsage(now, false)
	}
}

func (t *dimTurn) onTimelineEvent(ctx context.Context, branchID string, ev rawEventWire) {
	branchID = firstNonEmpty(branchID, t.branchID)
	primary := branchID == t.branchID && ev.ParentCallID == ""
	eventType := ev.Type + "/" + ev.Name
	if primary && t.handleTurnBoundary(eventType, ev.Data) {
		return
	}
	active := primary && t.isActiveTurn()
	// Child calls can ask questions, while only this turn's own tool calls
	// are rendered in the transcript.
	switch eventType {
	case "step/tool-call":
		var d toolCallDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			if active {
				t.settleOpenRetries("completed")
				t.finishOpenBlock("completed")
			}
			for _, call := range d.Calls {
				if active {
					t.emitToolCall(call)
				}
				if cutoff := t.questionThrough[branchID]; call.Name == "ask_user" && (cutoff == 0 || ev.Sequence > cutoff) {
					t.onAskUserToolCall(branchID, ev.ID, d.RequestID, call)
				}
			}
		}
		return
	case "step/tool-completed":
		var d toolCompletedDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.CallID != "" {
			t.resolveQuestionForCall(branchID, d.CallEventID, d.RequestID, d.CallID)
			if active {
				t.finishToolCall(d.CallID, "", d.Result)
			}
		}
		return
	case "step/tool-result":
		var d toolResultDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			for _, item := range d.Results {
				t.resolveQuestionForCall(branchID, d.CallEventID, d.RequestID, item.CallID)
				if active {
					t.finishToolCall(item.CallID, "", item.Result)
				}
			}
		}
		return
	}
	if !active {
		return
	}

	now := time.Now()
	switch eventType {
	case "step/model-start":
		t.speed.ResumeGeneration(now)
	case "step/thinking":
		var d deltaDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			st := t.streamState(t.thinkingStreams, firstNonEmpty(d.RequestID, "default"))
			if missing := st.applyCommitted(d.Delta); missing != "" {
				t.settleOpenRetries("completed")
				t.emitStreamDelta("reasoning", missing)
				t.speed.RecordDelta(now, missing)
			}
		}
	case "step/text":
		var d deltaDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			st := t.streamState(t.textStreams, firstNonEmpty(d.RequestID, "default"))
			if missing := st.applyCommitted(d.Delta); missing != "" {
				t.settleOpenRetries("completed")
				t.emitStreamDelta("assistant", missing)
				t.speed.RecordDelta(now, missing)
			}
		}
	case "step/tool-use-start":
		var d toolUseStartDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.CallID != "" {
			t.settleOpenRetries("completed")
			t.finishOpenBlock("completed")
			if t.isPlanTool(d.CallID, d.Name) {
				t.planToolIDs[d.CallID] = true
				return
			}
			st := t.ensureTool(d.CallID, d.Name)
			t.emitTool(st)
		}
	case "step/tool-use":
		var d toolUseDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.Call.ID != "" {
			t.settleOpenRetries("completed")
			t.finishOpenBlock("completed")
			t.emitToolCall(d.Call)
		}
	case "step/tool-start":
		var d toolStartDataWire
		if json.Unmarshal(ev.Data, &d) == nil && d.CallID != "" {
			t.settleOpenRetries("completed")
			if t.planToolIDs[d.CallID] {
				return
			}
			st := t.ensureTool(d.CallID, "")
			st.status = "inProgress"
			t.emitTool(st)
		}
	case "step/model-output-end":
		var d modelOutputEndDataWire
		if json.Unmarshal(ev.Data, &d) == nil {
			t.finishOpenBlock("completed")
			t.speed.PauseGeneration(now)
			if d.Status == "failed" {
				t.settleOpenRetries("failed")
				t.lastError = formatDimModelFailure(d)
			} else if d.Status == "cancelled" {
				t.settleOpenRetries("cancelled")
				if d.Reason != "" {
					t.lastError = d.Reason
				}
			} else {
				t.settleOpenRetries("completed")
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
	}
}

func (t *dimTurn) handleTurnBoundary(eventType string, data json.RawMessage) bool {
	switch eventType {
	case "turn/start":
		// A resumed branch can already have work in progress. The consumed
		// input event identifies which turn belongs to Kephal's submission.
		var started turnStartDataWire
		if json.Unmarshal(data, &started) == nil && started.TurnID != "" {
			t.observedTurnID = started.TurnID
			if t.pendingConsumed {
				t.pendingConsumed = false
				t.startObservedTurn()
			}
		}
	case "input/consumed", "input/deleted":
		var input inputEventDataWire
		if json.Unmarshal(data, &input) != nil || input.InputID == "" {
			return true
		}
		initial := input.InputID == t.pendingInputID
		ctrlID, steered := t.pendingSteers[input.InputID]
		if initial {
			t.pendingInputID = ""
		}
		delete(t.pendingSteers, input.InputID)
		if eventType == "input/consumed" && (initial || (steered && t.pendingInputID == "")) {
			if t.observedTurnID != "" && t.observedTurnID != t.activeTurnID {
				t.pendingConsumed = false
				t.startObservedTurn()
			} else if t.activeTurnID == "" || t.turnEnded {
				t.pendingConsumed = true
			}
		} else if eventType == "input/deleted" {
			if steered && ctrlID != "" {
				_ = t.sink.Update(agent.Update{ID: ctrlID, Kind: "steer", Status: "declined"})
			}
			if initial {
				t.declinePendingSteers()
				t.pendingConsumed = false
				t.endTurn("cancelled", "Dim withdrew the input before the turn started.")
			}
		}
	case "turn/end":
		var ended turnEndDataWire
		if t.isActiveTurn() && json.Unmarshal(data, &ended) == nil && ended.TurnID == t.activeTurnID {
			t.endTurn(ended.Status, firstNonEmpty(ended.Error, ended.Reason))
		}
	case "branch/end":
		t.endSession("Dim conversation branch ended.")
	default:
		return false
	}
	return true
}

func (t *dimTurn) startObservedTurn() {
	if t.observedTurnID == "" || t.observedTurnID == t.activeTurnID {
		return
	}
	t.activeTurnID = t.observedTurnID
	t.turnEnded = false
	t.lastError = ""
	_ = t.sink.Started(t.activeTurnID)
	t.speed.ResumeGeneration(time.Now())
}

func (t *dimTurn) isActiveTurn() bool {
	return !t.turnEnded && t.activeTurnID != "" && t.activeTurnID == t.observedTurnID
}

func (t *dimTurn) endTurn(status, reason string) {
	t.turnEnded = true
	t.turnEndStatus = status
	t.turnEndReason = reason
	if !strings.EqualFold(status, "completed") || t.cancelling {
		t.declinePendingSteers()
		t.pendingConsumed = false
	}
	t.finishAll(mapTurnStatusToUpdateStatus(status))
}

func (t *dimTurn) endSession(reason string) {
	if !t.turnEnded || len(t.pendingSteers) > 0 || t.pendingConsumed {
		status := "failed"
		if t.cancelling {
			status = "cancelled"
		}
		t.endTurn(status, reason)
	}
	t.declinePendingSteers()
	t.pendingConsumed = false
}

func (t *dimTurn) restoreQuestions(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	t.restoreBranchQuestions(ctx, t.branchID)
	var directory struct {
		Branches []struct {
			ID    string `json:"branchId"`
			State string `json:"state"`
		} `json:"branches"`
	}
	if err := t.rpc.Call(ctx, "session.branches", sessionIDParams{SessionID: t.sessionID}, &directory); err != nil {
		return
	}
	for _, branch := range directory.Branches {
		if branch.State == "open" && branch.ID != "" && branch.ID != t.branchID && ctx.Err() == nil {
			t.restoreBranchQuestions(ctx, branch.ID)
		}
	}
}

func (t *dimTurn) restoreBranchQuestions(ctx context.Context, branchID string) {
	params := pendingQuestionsParams{SessionID: t.sessionID, BranchID: branchID}
	var batches []pendingQuestionBatch
	for {
		var page pendingQuestionsResult
		if err := t.rpc.Call(ctx, "session.question.pending", params, &page); err != nil {
			return
		}
		batches = append(batches, page.Batches...)
		if len(page.Next) == 0 || string(page.Next) == "null" {
			t.questionThrough[branchID] = page.Through
			break
		}
		params.Through = page.Through
		params.After = page.Next
	}
	for _, batch := range batches {
		for _, call := range batch.Calls {
			t.onAskUserToolCall(branchID, batch.EventID, batch.RequestID, call)
		}
	}
}

func (t *dimTurn) onAskUserToolCall(branchID, eventID, requestID string, call toolCallWire) {
	qID := firstNonEmpty(eventID, requestID) + ":" + call.ID
	if _, exists := t.pendingQuestions[qID]; exists {
		return
	}
	qs, ok := parseDimQuestions(call.Input)
	if !ok {
		return
	}
	summary, err := buildKephalAskUserSummary(qs)
	if err != nil {
		return
	}
	t.pendingQuestions[qID] = pendingQuestionEntry{
		branchID:  branchID,
		eventID:   eventID,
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

func (t *dimTurn) resolveQuestionForCall(branchID, eventID, requestID, callID string) {
	for id, entry := range t.pendingQuestions {
		if entry.branchID == branchID && entry.callID == callID &&
			(eventID == "" || entry.eventID == eventID) && (requestID == "" || entry.requestID == requestID) {
			delete(t.pendingQuestions, id)
			_ = t.sink.ApprovalResolved(id, "resolved")
		}
	}
}

func (t *dimTurn) onApprovalRequest(req approvalRequestNoticeWire) {
	if _, seen := t.approvalBranches[req.RequestID]; seen || req.RequestID == "" {
		return
	}
	branchID := firstNonEmpty(req.BranchID, t.branchID, "main")
	t.approvalBranches[req.RequestID] = branchID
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

func (t *dimTurn) resolveApproval(id, state string) {
	if t.approvalBranches[id] != "" {
		// Retain the ID so a replay racing the live stream cannot reopen it.
		t.approvalBranches[id] = ""
		_ = t.sink.ApprovalResolved(id, state)
		t.speed.ResumeGeneration(time.Now())
	}
}

func (t *dimTurn) isPlanTool(callID, name string) bool {
	if callID != "" && t.planToolIDs[callID] {
		return true
	}
	return agent.IsPlanToolName(name)
}

func (t *dimTurn) tryEmitPlanFromRaw(raw json.RawMessage) bool {
	planJSON, planStatus, ok := agent.DecodeStepsPlan(raw)
	if !ok {
		return false
	}
	_ = t.sink.Update(agent.Update{
		ID:     "dim-plan",
		Kind:   "plan",
		Title:  "Plan",
		Text:   planJSON,
		Status: planStatus,
	})
	return true
}

func (t *dimTurn) tryEmitPlanFromToolInput(input any) bool {
	if input == nil {
		return false
	}
	switch v := input.(type) {
	case json.RawMessage:
		return t.tryEmitPlanFromRaw(v)
	case string:
		return t.tryEmitPlanFromRaw(json.RawMessage(v))
	default:
		b, err := json.Marshal(v)
		if err != nil {
			return false
		}
		return t.tryEmitPlanFromRaw(json.RawMessage(b))
	}
}

func (t *dimTurn) tryEmitPlanFromToolResult(res toolResultWire) bool {
	if len(res.StructuredContent) > 0 && t.tryEmitPlanFromToolInput(res.StructuredContent) {
		return true
	}
	if len(res.Content) > 0 {
		if t.tryEmitPlanFromRaw(res.Content) {
			return true
		}
		var text string
		if json.Unmarshal(res.Content, &text) == nil && t.tryEmitPlanFromRaw(json.RawMessage(text)) {
			return true
		}
		var blocks []struct {
			Text string `json:"text"`
		}
		if json.Unmarshal(res.Content, &blocks) == nil {
			for _, b := range blocks {
				if t.tryEmitPlanFromRaw(json.RawMessage(b.Text)) {
					return true
				}
			}
		}
	}
	return false
}

func (t *dimTurn) emitToolCall(call toolCallWire) {
	if t.isPlanTool(call.ID, call.Name) {
		if call.ID != "" {
			t.planToolIDs[call.ID] = true
		}
		t.tryEmitPlanFromToolInput(call.Input)
		return
	}
	tool := t.ensureTool(call.ID, call.Name)
	tool.argumentsCommitted = true
	tool.input = ""
	if len(call.Input) > 0 {
		tool.input = compactAnyJSON(call.Input)
	}
	t.emitTool(tool)
}

func (t *dimTurn) finishToolCall(callID, callName string, res toolResultWire) {
	if t.isPlanTool(callID, callName) {
		if callID != "" {
			t.planToolIDs[callID] = true
		}
		t.tryEmitPlanFromToolResult(res)
		if res.IsError == nil || !*res.IsError {
			return
		}
	}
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

func (t *dimTurn) recordOpenRetry(id, text string) {
	for i := range t.openRetries {
		if t.openRetries[i].ID == id {
			if t.openRetries[i].Text == text {
				return
			}
			t.openRetries[i].Text = text
			_ = t.sink.Update(t.openRetries[i])
			return
		}
	}
	// Any earlier pending retry attempt failed before advancing to this attempt.
	t.settleOpenRetries("failed")
	u := agent.Update{
		ID:     id,
		Kind:   "event",
		Title:  "retry",
		Text:   text,
		Status: "inProgress",
	}
	t.openRetries = append(t.openRetries, u)
	_ = t.sink.Update(u)
}

func (t *dimTurn) settleOpenRetries(status string) {
	if len(t.openRetries) == 0 {
		return
	}
	for _, u := range t.openRetries {
		u.Status = status
		_ = t.sink.Update(u)
	}
	t.openRetries = nil
}

func (t *dimTurn) finishAll(status string) {
	t.settleOpenRetries(status)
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
	case "completed":
		return agent.Result(domain.Completed, "")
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
	case "title", "reviewer", "subagent-readonly", domain.RoleDAGNodeReadOnly:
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
