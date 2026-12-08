package app

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	openCodeOAuthClientID   = "kephal"
	openCodeOAuthGrantDev   = "urn:ietf:params:oauth:grant-type:device_code"
	openCodeOAuthFileName   = "opencode-oauth.json"
	openCodeOAuthMaxBytes   = 128 << 10
	openCodeOAuthMinPollSec = 1
	openCodeOAuthDefPollSec = 5
	openCodeOAuthMaxPollSec = 60
	openCodeOAuthSlowDown   = 5 * time.Second
)

// ProviderOAuthStartParams parameterizes `providers.oauth.start`.
type ProviderOAuthStartParams struct {
	ProviderID string `json:"provider_id"`
	BaseURL    string `json:"base_url,omitempty"`
}

// ProviderOAuthParams parameterizes `providers.oauth.status`, `.cancel`, and `.logout`.
type ProviderOAuthParams struct {
	ProviderID string `json:"provider_id,omitempty"`
}

// ProviderOAuthStatus describes the public (secret-free) OAuth connection and
// device-authorization status for one custom model provider (e.g. OpenCode Go).
type ProviderOAuthStatus struct {
	ProviderID string    `json:"provider_id"`
	Connected  bool      `json:"connected"`
	Email      string    `json:"email,omitempty"`
	AccountID  string    `json:"account_id,omitempty"`
	OrgID      string    `json:"org_id,omitempty"`
	OrgName    string    `json:"org_name,omitempty"`
	Server     string    `json:"server,omitempty"`
	ExpiresAt  int64     `json:"expires_at,omitempty"`
	NeedsAuth  bool      `json:"needs_auth,omitempty"`
	LastError  string    `json:"last_error,omitempty"`
	State      AuthJobState `json:"state,omitempty"`
	AuthURL    string    `json:"auth_url,omitempty"`
	UserCode   string    `json:"user_code,omitempty"`
	Message    string    `json:"message,omitempty"`
	Error      string    `json:"error,omitempty"`
}

// ProviderOAuthStatusResponse is returned by `providers.oauth.status`.
type ProviderOAuthStatusResponse struct {
	Providers map[string]ProviderOAuthStatus `json:"providers,omitempty"`
}

type openCodeOAuthToken struct {
	Server       string `json:"server"`
	Access       string `json:"access"`
	Refresh      string `json:"refresh"`
	ExpiresAt    int64  `json:"expires_at"`    // Unix milliseconds
	RefreshAfter int64  `json:"refresh_after"` // Unix milliseconds
	AccountID    string `json:"account_id,omitempty"`
	Email        string `json:"email,omitempty"`
	OrgID        string `json:"org_id,omitempty"`
	OrgName      string `json:"org_name,omitempty"`
	UpdatedAt    int64  `json:"updated_at,omitempty"`
	NeedsAuth    bool   `json:"needs_auth,omitempty"`
	LastError    string `json:"last_error,omitempty"`
}

type openCodeOAuthDiskStore struct {
	Version   int                           `json:"version"`
	Providers map[string]openCodeOAuthToken `json:"providers,omitempty"`
}

type openCodeOAuthJob struct {
	id        uint64
	provider  string
	state     AuthJobState
	authURL   string
	userCode  string
	message   string
	errMsg    string
	cancel    context.CancelFunc
	startedAt time.Time
}

type openCodeOAuthManager struct {
	mu           sync.Mutex
	storePath    string
	tokens       map[string]openCodeOAuthToken
	jobs         map[string]*openCodeOAuthJob
	refreshLocks map[string]*sync.Mutex
	nextJobID    uint64
	client       *http.Client
	nowFn        func() time.Time
	onUpdated    func(providerID string)
}

func newOpenCodeOAuthManager(dataDir string, onUpdated func(providerID string)) *openCodeOAuthManager {
	storePath := ""
	if strings.TrimSpace(dataDir) != "" {
		storePath = filepath.Join(strings.TrimSpace(dataDir), openCodeOAuthFileName)
	}
	m := &openCodeOAuthManager{
		storePath:    storePath,
		tokens:       make(map[string]openCodeOAuthToken),
		jobs:         make(map[string]*openCodeOAuthJob),
		refreshLocks: make(map[string]*sync.Mutex),
		client:       &http.Client{Timeout: 20 * time.Second},
		nowFn:        time.Now,
		onUpdated:    onUpdated,
	}
	m.loadFromDiskLocked()
	return m
}

func (m *openCodeOAuthManager) now() time.Time {
	if m != nil && m.nowFn != nil {
		return m.nowFn()
	}
	return time.Now()
}

func normalizeOpenCodeOAuthKey(providerID string) string {
	slug := domain.SanitizeProviderSlug(providerID)
	if slug == "" {
		return "opencode-go"
	}
	return slug
}

func (m *openCodeOAuthManager) refreshLockFor(key string) *sync.Mutex {
	m.mu.Lock()
	defer m.mu.Unlock()
	lk := m.refreshLocks[key]
	if lk == nil {
		lk = &sync.Mutex{}
		m.refreshLocks[key] = lk
	}
	return lk
}

func (m *openCodeOAuthManager) loadFromDiskLocked() {
	if m.storePath == "" {
		return
	}
	raw, err := os.ReadFile(m.storePath)
	if err != nil {
		return
	}
	var doc openCodeOAuthDiskStore
	if json.Unmarshal(raw, &doc) != nil || len(doc.Providers) == 0 {
		return
	}
	for k, v := range doc.Providers {
		nk := normalizeOpenCodeOAuthKey(k)
		if strings.TrimSpace(v.Refresh) != "" || strings.TrimSpace(v.Access) != "" || v.NeedsAuth {
			m.tokens[nk] = v
		}
	}
}

func (m *openCodeOAuthManager) persistLocked() error {
	if m.storePath == "" {
		return nil
	}
	doc := openCodeOAuthDiskStore{
		Version:   1,
		Providers: make(map[string]openCodeOAuthToken, len(m.tokens)),
	}
	for k, v := range m.tokens {
		doc.Providers[k] = v
	}
	data, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	dir := filepath.Dir(m.storePath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".kephal-opencode-oauth-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, m.storePath)
}

func (m *openCodeOAuthManager) Close() {
	if m == nil {
		return
	}
	m.mu.Lock()
	var cancels []context.CancelFunc
	for _, j := range m.jobs {
		if j != nil && j.cancel != nil {
			cancels = append(cancels, j.cancel)
			j.cancel = nil
		}
	}
	m.mu.Unlock()
	for _, fn := range cancels {
		fn()
	}
}

func (m *openCodeOAuthManager) statusForLocked(key string) ProviderOAuthStatus {
	st := ProviderOAuthStatus{ProviderID: key}
	if tok, ok := m.tokens[key]; ok {
		st.Email = tok.Email
		st.AccountID = tok.AccountID
		st.OrgID = tok.OrgID
		st.OrgName = tok.OrgName
		st.Server = tok.Server
		st.ExpiresAt = tok.ExpiresAt
		st.NeedsAuth = tok.NeedsAuth
		st.LastError = tok.LastError
		st.Connected = !tok.NeedsAuth && strings.TrimSpace(tok.Refresh) != "" && strings.TrimSpace(tok.Access) != ""
	}
	if j, ok := m.jobs[key]; ok && j != nil {
		st.State = j.state
		st.AuthURL = j.authURL
		st.UserCode = j.userCode
		st.Message = j.message
		st.Error = j.errMsg
	}
	return st
}

func (m *openCodeOAuthManager) Status(providerID string) ProviderOAuthStatus {
	key := normalizeOpenCodeOAuthKey(providerID)
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.statusForLocked(key)
}

func (m *openCodeOAuthManager) AllStatuses(providerIDs []string) ProviderOAuthStatusResponse {
	m.mu.Lock()
	defer m.mu.Unlock()
	keys := make(map[string]bool, len(m.tokens)+len(m.jobs)+len(providerIDs))
	for k := range m.tokens {
		keys[k] = true
	}
	for k := range m.jobs {
		keys[k] = true
	}
	for _, raw := range providerIDs {
		if slug := domain.SanitizeProviderSlug(raw); slug != "" {
			keys[slug] = true
		}
	}
	out := make(map[string]ProviderOAuthStatus, len(keys))
	for k := range keys {
		out[k] = m.statusForLocked(k)
	}
	return ProviderOAuthStatusResponse{Providers: out}
}

// ConfigFingerprint returns a secret-free summary string for quota cache invalidation.
func (m *openCodeOAuthManager) ConfigFingerprint(providerID string) string {
	if m == nil {
		return ""
	}
	key := normalizeOpenCodeOAuthKey(providerID)
	m.mu.Lock()
	defer m.mu.Unlock()
	tok, ok := m.tokens[key]
	if !ok {
		return "none"
	}
	return fmt.Sprintf("conn=%t:need=%t:org=%s:upd=%d",
		!tok.NeedsAuth && tok.Access != "",
		tok.NeedsAuth,
		tok.OrgID,
		tok.UpdatedAt,
	)
}

type openCodeDeviceCodeResponse struct {
	DeviceCode              string  `json:"device_code"`
	UserCode                string  `json:"user_code"`
	VerificationURI         string  `json:"verification_uri"`
	VerificationURIComplete string  `json:"verification_uri_complete"`
	ExpiresIn               float64 `json:"expires_in"`
	Interval                float64 `json:"interval"`
	Error                   string  `json:"error"`
}

type openCodeDeviceTokenResponse struct {
	AccessToken  string  `json:"access_token"`
	RefreshToken string  `json:"refresh_token"`
	ExpiresIn    float64 `json:"expires_in"`
	OrgID        *string `json:"org_id"`
	Error        string  `json:"error"`
}

type openCodeUserResponse struct {
	ID    string `json:"id"`
	Email string `json:"email"`
}

type openCodeOrgResponse struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

func resolveOpenCodeVerificationURL(consoleServer, verificationComplete, verificationURI string) (string, error) {
	srvURL, err := url.Parse(strings.TrimSpace(consoleServer))
	if err != nil || (srvURL.Scheme != "http" && srvURL.Scheme != "https") || srvURL.Host == "" {
		return "", errors.New("invalid OpenCode Console URL")
	}
	baseRef, err := url.Parse(strings.TrimRight(consoleServer, "/") + "/")
	if err != nil {
		return "", err
	}
	rawLink := strings.TrimSpace(verificationComplete)
	if rawLink == "" {
		rawLink = strings.TrimSpace(verificationURI)
	}
	if rawLink == "" {
		return "", errors.New("OpenCode Console returned an empty verification URL")
	}
	target, err := baseRef.Parse(rawLink)
	if err != nil {
		return "", fmt.Errorf("invalid verification URL: %w", err)
	}
	if (target.Scheme != "http" && target.Scheme != "https") ||
		!strings.EqualFold(target.Scheme, srvURL.Scheme) ||
		!strings.EqualFold(target.Host, srvURL.Host) ||
		target.User != nil {
		return "", errors.New("OpenCode Console returned a verification URL on an unexpected host")
	}
	return target.String(), nil
}

func (m *openCodeOAuthManager) postJSON(ctx context.Context, endpoint string, payload map[string]any) (int, []byte, error) {
	rawReq, err := json.Marshal(payload)
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(rawReq))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", magpieClientUserAgent)
	resp, err := m.client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, openCodeOAuthMaxBytes))
	return resp.StatusCode, body, err
}

func (m *openCodeOAuthManager) getJSON(ctx context.Context, endpoint, bearerToken string, dst any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", magpieClientUserAgent)
	if strings.TrimSpace(bearerToken) != "" {
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(bearerToken))
	}
	resp, err := m.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, openCodeOAuthMaxBytes))
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return json.Unmarshal(body, dst)
}

func computeTokenExpiryWindows(now time.Time, expiresInSec float64) (expiresAtMs, refreshAfterMs int64) {
	if expiresInSec <= 0 {
		expiresInSec = 3600
	}
	lifetime := time.Duration(expiresInSec * float64(time.Second))
	if lifetime < 5*time.Second {
		lifetime = 5 * time.Second
	}
	buffer := 5 * time.Minute
	if half := lifetime / 2; buffer > half {
		buffer = half
	}
	exp := now.Add(lifetime)
	ref := exp.Add(-buffer)
	return exp.UnixMilli(), ref.UnixMilli()
}

// StartLogin initiates the OpenCode Console OAuth 2.0 device authorization flow
// and launches background polling until the user approves, cancels, or the code expires.
func (m *openCodeOAuthManager) StartLogin(parentCtx context.Context, providerID, providerBaseURL string) (ProviderOAuthStatus, error) {
	key := normalizeOpenCodeOAuthKey(providerID)
	server := strings.TrimRight(domain.OpenCodeConsoleBaseURL(providerBaseURL), "/")

	reqCtx, cancelReq := context.WithTimeout(parentCtx, 15*time.Second)
	defer cancelReq()

	status, body, err := m.postJSON(reqCtx, server+"/auth/device/code", map[string]any{
		"client_id":          openCodeOAuthClientID,
		"supports_org_scope": true,
	})
	if err != nil {
		return ProviderOAuthStatus{}, fmt.Errorf("failed to start OpenCode OAuth sign-in: %w", err)
	}
	var dev openCodeDeviceCodeResponse
	if err := json.Unmarshal(body, &dev); err != nil {
		return ProviderOAuthStatus{}, fmt.Errorf("OpenCode Console returned an invalid device response (HTTP %d)", status)
	}
	if status < 200 || status >= 300 || strings.TrimSpace(dev.Error) != "" {
		errCode := strings.TrimSpace(dev.Error)
		if errCode != "" {
			return ProviderOAuthStatus{}, fmt.Errorf("OpenCode Console rejected sign-in start (%s)", errCode)
		}
		return ProviderOAuthStatus{}, fmt.Errorf("OpenCode Console sign-in request failed (HTTP %d)", status)
	}
	deviceCode := strings.TrimSpace(dev.DeviceCode)
	userCode := strings.TrimSpace(dev.UserCode)
	if deviceCode == "" || userCode == "" {
		return ProviderOAuthStatus{}, errors.New("OpenCode Console returned an incomplete device authorization code")
	}
	verifyURL, err := resolveOpenCodeVerificationURL(server, dev.VerificationURIComplete, dev.VerificationURI)
	if err != nil {
		return ProviderOAuthStatus{}, err
	}

	expiresInSec := dev.ExpiresIn
	if expiresInSec <= 0 {
		expiresInSec = 600
	}
	intervalSec := dev.Interval
	if intervalSec <= 0 {
		intervalSec = openCodeOAuthDefPollSec
	}
	if intervalSec < openCodeOAuthMinPollSec {
		intervalSec = openCodeOAuthMinPollSec
	}
	if intervalSec > openCodeOAuthMaxPollSec {
		intervalSec = openCodeOAuthMaxPollSec
	}
	pollInterval := time.Duration(intervalSec * float64(time.Second))
	deadline := m.now().Add(time.Duration(expiresInSec * float64(time.Second)))

	pollCtx, cancelPoll := context.WithCancel(parentCtx)

	m.mu.Lock()
	if prev := m.jobs[key]; prev != nil && prev.cancel != nil {
		prev.cancel()
	}
	m.nextJobID++
	jobID := m.nextJobID
	job := &openCodeOAuthJob{
		id:        jobID,
		provider:  key,
		state:     AuthRunning,
		authURL:   verifyURL,
		userCode:  userCode,
		message:   "Open the OpenCode Console link, confirm the code, and select a workspace with Go.",
		cancel:    cancelPoll,
		startedAt: m.now().UTC(),
	}
	m.jobs[key] = job
	snapshot := m.statusForLocked(key)
	m.mu.Unlock()

	go m.pollDeviceToken(pollCtx, key, jobID, server, deviceCode, pollInterval, deadline)
	return snapshot, nil
}

func (m *openCodeOAuthManager) pollDeviceToken(
	ctx context.Context,
	key string,
	jobID uint64,
	server, deviceCode string,
	interval time.Duration,
	deadline time.Time,
) {
	finish := func(state AuthJobState, msg, errMsg string) {
		m.mu.Lock()
		cur := m.jobs[key]
		if cur != nil && cur.id == jobID {
			cur.state = state
			cur.message = msg
			cur.errMsg = errMsg
			cur.cancel = nil
		}
		m.mu.Unlock()
	}

	wait := interval
	for {
		rem := deadline.Sub(m.now())
		if rem <= 0 {
			finish(AuthFailed, "OpenCode sign-in code expired. Start sign-in again.", "expired_token")
			return
		}
		sleepFor := wait
		if sleepFor > rem {
			sleepFor = rem
		}
		timer := time.NewTimer(sleepFor)
		select {
		case <-ctx.Done():
			timer.Stop()
			finish(AuthCancelled, "OpenCode sign-in cancelled.", "")
			return
		case <-timer.C:
		}
		if m.now().After(deadline) {
			finish(AuthFailed, "OpenCode sign-in code expired. Start sign-in again.", "expired_token")
			return
		}

		reqCtx, cancelReq := context.WithTimeout(ctx, 15*time.Second)
		status, body, err := m.postJSON(reqCtx, server+"/auth/device/token", map[string]any{
			"grant_type":  openCodeOAuthGrantDev,
			"device_code": deviceCode,
			"client_id":   openCodeOAuthClientID,
		})
		cancelReq()
		if err != nil {
			if ctx.Err() != nil {
				finish(AuthCancelled, "OpenCode sign-in cancelled.", "")
				return
			}
			// Transient network error while polling: wait and retry until deadline.
			continue
		}

		var tok openCodeDeviceTokenResponse
		if json.Unmarshal(body, &tok) != nil {
			if status >= 500 {
				continue
			}
			finish(AuthFailed, fmt.Sprintf("OpenCode Console returned an invalid token response (HTTP %d).", status), "invalid_response")
			return
		}

		if errCode := strings.TrimSpace(tok.Error); errCode != "" {
			switch errCode {
			case "authorization_pending":
				continue
			case "slow_down":
				wait += openCodeOAuthSlowDown
				if wait > time.Minute {
					wait = time.Minute
				}
				continue
			case "access_denied":
				finish(AuthFailed, "OpenCode sign-in was denied in the browser.", errCode)
				return
			case "expired_token":
				finish(AuthFailed, "OpenCode sign-in code expired. Start sign-in again.", errCode)
				return
			default:
				finish(AuthFailed, fmt.Sprintf("OpenCode sign-in failed (%s).", errCode), errCode)
				return
			}
		}

		if status < 200 || status >= 300 {
			finish(AuthFailed, fmt.Sprintf("OpenCode sign-in failed (HTTP %d).", status), fmt.Sprintf("http_%d", status))
			return
		}

		access := strings.TrimSpace(tok.AccessToken)
		refresh := strings.TrimSpace(tok.RefreshToken)
		if access == "" || refresh == "" {
			finish(AuthFailed, "OpenCode Console returned incomplete OAuth credentials.", "invalid_token")
			return
		}

		now := m.now()
		expMs, refMs := computeTokenExpiryWindows(now, tok.ExpiresIn)
		rec := openCodeOAuthToken{
			Server:       server,
			Access:       access,
			Refresh:      refresh,
			ExpiresAt:    expMs,
			RefreshAfter: refMs,
			UpdatedAt:    now.Unix(),
		}
		if tok.OrgID != nil {
			rec.OrgID = strings.TrimSpace(*tok.OrgID)
		}

		// Best-effort account and workspace metadata lookup; never fail sign-in if this call fails.
		metaCtx, cancelMeta := context.WithTimeout(ctx, 8*time.Second)
		m.populateAccountMetadata(metaCtx, server, &rec)
		cancelMeta()

		// Save under per-provider refresh lock so token writes are strictly ordered.
		lk := m.refreshLockFor(key)
		lk.Lock()
		m.mu.Lock()
		cur := m.jobs[key]
		if cur == nil || cur.id != jobID {
			m.mu.Unlock()
			lk.Unlock()
			return
		}
		m.tokens[key] = rec
		persistErr := m.persistLocked()
		if persistErr != nil {
			cur.state = AuthFailed
			cur.message = "Failed to save OpenCode OAuth credentials: " + persistErr.Error()
			cur.errMsg = persistErr.Error()
		} else {
			cur.state = AuthSucceeded
			cur.message = "Signed in to OpenCode."
			cur.errMsg = ""
		}
		cur.cancel = nil
		m.mu.Unlock()
		lk.Unlock()

		if persistErr == nil && m.onUpdated != nil {
			m.onUpdated(key)
		}
		return
	}
}

func (m *openCodeOAuthManager) populateAccountMetadata(ctx context.Context, server string, rec *openCodeOAuthToken) {
	if rec == nil || strings.TrimSpace(rec.Access) == "" {
		return
	}
	var user openCodeUserResponse
	var orgs []openCodeOrgResponse
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_ = m.getJSON(ctx, server+"/api/user", rec.Access, &user)
	}()
	go func() {
		defer wg.Done()
		_ = m.getJSON(ctx, server+"/api/orgs", rec.Access, &orgs)
	}()
	wg.Wait()

	if id := strings.TrimSpace(user.ID); id != "" {
		rec.AccountID = id
	}
	if email := strings.TrimSpace(user.Email); email != "" {
		rec.Email = email
	}
	if len(orgs) > 0 {
		if rec.OrgID != "" {
			for _, o := range orgs {
				if strings.TrimSpace(o.ID) == rec.OrgID {
					rec.OrgName = strings.TrimSpace(o.Name)
					break
				}
			}
		} else {
			sort.Slice(orgs, func(i, j int) bool {
				ni, nj := strings.ToLower(strings.TrimSpace(orgs[i].Name)), strings.ToLower(strings.TrimSpace(orgs[j].Name))
				if ni != nj {
					return ni < nj
				}
				return strings.TrimSpace(orgs[i].ID) < strings.TrimSpace(orgs[j].ID)
			})
			rec.OrgID = strings.TrimSpace(orgs[0].ID)
			rec.OrgName = strings.TrimSpace(orgs[0].Name)
		}
	}
}

// CancelLogin aborts any in-flight device authorization flow for providerID.
func (m *openCodeOAuthManager) CancelLogin(providerID string) ProviderOAuthStatus {
	key := normalizeOpenCodeOAuthKey(providerID)
	m.mu.Lock()
	if j := m.jobs[key]; j != nil {
		if j.cancel != nil {
			j.cancel()
			j.cancel = nil
		}
		if j.state == AuthRunning {
			j.state = AuthCancelled
			j.message = "OpenCode sign-in cancelled."
			j.errMsg = ""
		}
	}
	st := m.statusForLocked(key)
	m.mu.Unlock()
	return st
}

// Logout revokes the stored OpenCode OAuth refresh token (best-effort RFC 7009)
// and deletes the local credential.
func (m *openCodeOAuthManager) Logout(ctx context.Context, providerID string) ProviderOAuthStatus {
	key := normalizeOpenCodeOAuthKey(providerID)
	lk := m.refreshLockFor(key)
	lk.Lock()

	m.mu.Lock()
	if j := m.jobs[key]; j != nil && j.cancel != nil {
		j.cancel()
		j.cancel = nil
	}
	delete(m.jobs, key)
	tok, had := m.tokens[key]
	delete(m.tokens, key)
	_ = m.persistLocked()
	st := m.statusForLocked(key)
	m.mu.Unlock()
	lk.Unlock()

	if had && strings.TrimSpace(tok.Refresh) != "" {
		server := strings.TrimRight(strings.TrimSpace(tok.Server), "/")
		if server == "" {
			server = domain.OpenCodeConsoleBaseURL("")
		}
		revokeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		_, _, _ = m.postJSON(revokeCtx, server+"/auth/oauth/revoke", map[string]any{
			"token":           tok.Refresh,
			"token_type_hint": "refresh_token",
			"client_id":       openCodeOAuthClientID,
		})
		cancel()
	}

	if m.onUpdated != nil {
		m.onUpdated(key)
	}
	return st
}

// ResolveBearerToken returns a valid OpenCode OAuth access token and optional
// workspace org ID for providerID. It serializes refreshes per provider so
// single-use rotating refresh tokens are never sent twice concurrently.
//
// When staleAccessToken is non-empty (e.g. after an upstream HTTP 401), a refresh
// is triggered only if the stored access token still matches staleAccessToken.
func (m *openCodeOAuthManager) ResolveBearerToken(ctx context.Context, providerID, providerBaseURL, staleAccessToken string) (accessToken, orgID string, err error) {
	if m == nil {
		return "", "", errors.New("OpenCode OAuth is not available")
	}
	key := normalizeOpenCodeOAuthKey(providerID)
	lk := m.refreshLockFor(key)
	lk.Lock()
	defer lk.Unlock()

	m.mu.Lock()
	tok, ok := m.tokens[key]
	m.mu.Unlock()
	if !ok || strings.TrimSpace(tok.Refresh) == "" {
		return "", "", errors.New("OpenCode OAuth is not signed in. Sign in from Settings -> Model Providers.")
	}
	if tok.NeedsAuth {
		return "", "", errors.New("OpenCode OAuth session expired or was revoked. Please sign in again.")
	}

	now := m.now()
	nowMs := now.UnixMilli()
	stale := strings.TrimSpace(staleAccessToken)
	needsRefresh := strings.TrimSpace(tok.Access) == "" ||
		(tok.RefreshAfter > 0 && nowMs >= tok.RefreshAfter) ||
		(tok.ExpiresAt > 0 && nowMs >= tok.ExpiresAt) ||
		(stale != "" && tok.Access == stale)

	if !needsRefresh {
		return tok.Access, tok.OrgID, nil
	}

	server := strings.TrimRight(strings.TrimSpace(tok.Server), "/")
	if server == "" {
		server = strings.TrimRight(domain.OpenCodeConsoleBaseURL(providerBaseURL), "/")
	}

	reqCtx, cancelReq := context.WithTimeout(ctx, 15*time.Second)
	status, body, reqErr := m.postJSON(reqCtx, server+"/auth/device/token", map[string]any{
		"grant_type":    "refresh_token",
		"refresh_token": tok.Refresh,
		"client_id":     openCodeOAuthClientID,
	})
	cancelReq()
	if reqErr != nil {
		// If the current access token hasn't actually expired yet and wasn't rejected, keep using it.
		if stale == "" && tok.Access != "" && tok.ExpiresAt > nowMs {
			return tok.Access, tok.OrgID, nil
		}
		return "", "", fmt.Errorf("failed to refresh OpenCode OAuth token: %w", reqErr)
	}

	var refreshed openCodeDeviceTokenResponse
	if json.Unmarshal(body, &refreshed) != nil {
		return "", "", fmt.Errorf("OpenCode OAuth refresh returned an invalid response (HTTP %d)", status)
	}

	if status == http.StatusBadRequest && strings.EqualFold(strings.TrimSpace(refreshed.Error), "invalid_grant") {
		tok.Access = ""
		tok.NeedsAuth = true
		tok.LastError = "Session expired or revoked. Sign in again."
		tok.UpdatedAt = now.Unix()
		m.mu.Lock()
		m.tokens[key] = tok
		_ = m.persistLocked()
		m.mu.Unlock()
		if m.onUpdated != nil {
			m.onUpdated(key)
		}
		return "", "", errors.New("OpenCode OAuth session expired or was revoked. Please sign in again.")
	}

	if status < 200 || status >= 300 || strings.TrimSpace(refreshed.Error) != "" {
		if errCode := strings.TrimSpace(refreshed.Error); errCode != "" {
			return "", "", fmt.Errorf("OpenCode OAuth refresh failed (%s)", errCode)
		}
		return "", "", fmt.Errorf("OpenCode OAuth refresh failed (HTTP %d)", status)
	}

	newAccess := strings.TrimSpace(refreshed.AccessToken)
	newRefresh := strings.TrimSpace(refreshed.RefreshToken)
	if newAccess == "" || newRefresh == "" {
		return "", "", errors.New("OpenCode OAuth refresh returned incomplete credentials")
	}

	expMs, refMs := computeTokenExpiryWindows(now, refreshed.ExpiresIn)
	tok.Access = newAccess
	tok.Refresh = newRefresh
	tok.ExpiresAt = expMs
	tok.RefreshAfter = refMs
	tok.NeedsAuth = false
	tok.LastError = ""
	tok.UpdatedAt = now.Unix()
	if refreshed.OrgID != nil {
		if oid := strings.TrimSpace(*refreshed.OrgID); oid != "" {
			if tok.OrgID != oid {
				tok.OrgID = oid
				tok.OrgName = ""
			}
		}
	}

	// Atomically persist rotated refresh token BEFORE releasing the lock!
	m.mu.Lock()
	m.tokens[key] = tok
	persistErr := m.persistLocked()
	m.mu.Unlock()
	if persistErr != nil {
		return "", "", fmt.Errorf("failed to persist refreshed OpenCode OAuth credentials: %w", persistErr)
	}
	if m.onUpdated != nil {
		m.onUpdated(key)
	}
	return tok.Access, tok.OrgID, nil
}

// --- App RPC handlers ---

func (a *App) providerOAuthStatus(p ProviderOAuthParams) ProviderOAuthStatusResponse {
	if a.openCodeOAuth == nil {
		return ProviderOAuthStatusResponse{}
	}
	if pid := strings.TrimSpace(p.ProviderID); pid != "" {
		st := a.openCodeOAuth.Status(pid)
		return ProviderOAuthStatusResponse{
			Providers: map[string]ProviderOAuthStatus{st.ProviderID: st},
		}
	}
	settings := a.runtimeSettings()
	var ids []string
	for _, prov := range settings.ModelProviders {
		if domain.ProviderSupportsOAuth(prov) {
			ids = append(ids, prov.ID)
		}
	}
	return a.openCodeOAuth.AllStatuses(ids)
}

func (a *App) startProviderOAuthLogin(ctx context.Context, p ProviderOAuthStartParams) (ProviderOAuthStatus, error) {
	if a.openCodeOAuth == nil {
		return ProviderOAuthStatus{}, errors.New("OpenCode OAuth manager is not initialized")
	}
	baseURL := strings.TrimSpace(p.BaseURL)
	pid := strings.TrimSpace(p.ProviderID)
	if baseURL == "" && pid != "" {
		for _, prov := range a.runtimeSettings().ModelProviders {
			if strings.EqualFold(prov.ID, pid) {
				baseURL = prov.BaseURL
				break
			}
		}
	}
	parentCtx := a.appCtx
	if parentCtx == nil {
		parentCtx = ctx
	}
	return a.openCodeOAuth.StartLogin(parentCtx, pid, baseURL)
}

func (a *App) cancelProviderOAuthLogin(p ProviderOAuthParams) ProviderOAuthStatus {
	if a.openCodeOAuth == nil {
		return ProviderOAuthStatus{}
	}
	return a.openCodeOAuth.CancelLogin(p.ProviderID)
}

func (a *App) logoutProviderOAuth(ctx context.Context, p ProviderOAuthParams) ProviderOAuthStatus {
	if a.openCodeOAuth == nil {
		return ProviderOAuthStatus{}
	}
	return a.openCodeOAuth.Logout(ctx, p.ProviderID)
}
