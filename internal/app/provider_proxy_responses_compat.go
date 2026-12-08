package app

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	maxResponsesProxyBodyBytes = 64 << 20  // 64 MiB for multi-turn image sessions
	maxProxyErrorInspectBytes  = 256 << 10 // 256 KiB cap for upstream 4xx inspection
)

type responsesToolImage struct {
	ImageURL string
	FileID   string
	Detail   string
}

func (img responsesToolImage) toResponsesPart() map[string]any {
	part := map[string]any{"type": "input_image"}
	if img.ImageURL != "" {
		part["image_url"] = img.ImageURL
	}
	if img.FileID != "" {
		part["file_id"] = img.FileID
	}
	if img.Detail != "" {
		part["detail"] = img.Detail
	}
	return part
}

func (img responsesToolImage) toChatPart() map[string]any {
	if img.ImageURL == "" {
		return nil
	}
	urlObj := map[string]any{"url": img.ImageURL}
	if img.Detail != "" {
		urlObj["detail"] = img.Detail
	}
	return map[string]any{
		"type":      "image_url",
		"image_url": urlObj,
	}
}

type toolImageGroup struct {
	callID string
	images []responsesToolImage
}

type responsesToolOutputRewriteStats struct {
	Model            string
	RewrittenOutputs int
	LiftedImages     int
}

func (p *providerProxy) isResponsesCompatCached(provID, model string) bool {
	key := responsesCompatCacheKey(provID, model)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.responsesCompatCache == nil {
		return false
	}
	return p.responsesCompatCache[key] || p.responsesCompatCache[responsesCompatCacheKey(provID, "")]
}

func (p *providerProxy) markResponsesCompatNeeded(provID, model string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.responsesCompatCache == nil {
		p.responsesCompatCache = make(map[string]bool)
	}
	p.responsesCompatCache[responsesCompatCacheKey(provID, model)] = true
}

func responsesCompatCacheKey(provID, model string) string {
	return strings.ToLower(strings.TrimSpace(provID)) + "\x00" + strings.ToLower(strings.TrimSpace(model))
}

// --- Route 4: Codex Native Responses Compatibility Proxy (`/_kephal/codex-provider/{providerID}/...`) ---
//
// Forwards native OpenAI Responses API traffic for Codex custom providers while keeping
// multimodal tool outputs (e.g. `view_image` emitting `function_call_output.output` arrays
// with `input_image` parts) compatible with strict Responses gateways such as OpenCode Go:
//   - Requests without non-string tool outputs pass through verbatim with zero mutation.
//   - Normal user message `input_image` parts are never altered.
//   - On OpenCode Go (or `user_message` mode, or cached incompatible gateways), non-string
//     `function_call_output` / `custom_tool_call_output` items are proactively rewritten so
//     `output` is a string and image parts are lifted into a trailing `user` message placed
//     immediately after each contiguous tool-output block.
//   - On other third-party gateways in `auto` mode, Kephal tries the native payload first and
//     transparently retries once with the rewritten payload if upstream returns a 400/422
//     tool-output schema validation error.
//   - If upstream still rejects the request (or `native` mode hits a schema validation error),
//     Kephal returns a readable OpenAI-format error explaining the limitation clearly.
func (p *providerProxy) handleCodexResponsesCompatProxy(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/_kephal/codex-provider/")
	provID, subPath, _ := strings.Cut(rest, "/")
	provID = domain.SanitizeProviderSlug(provID)
	if provID == "" {
		writeProxyJSONError(w, http.StatusBadRequest, "missing provider id")
		return
	}

	settings := p.getSettings()
	var prov domain.CustomModelProvider
	found := false
	for _, cand := range settings.ModelProviders {
		if domain.IsUnsupportedProviderAPI(cand.API) {
			continue
		}
		norm := cand.Clone()
		if norm.SupportsRuntime("codex") && strings.EqualFold(norm.ID, provID) {
			prov = norm
			found = true
			break
		}
	}
	if !found || prov.BaseURL == "" {
		writeProxyJSONError(w, http.StatusNotFound, fmt.Sprintf("Codex custom provider %q is not enabled or not configured", provID))
		return
	}

	upstreamBase := strings.TrimRight(prov.BaseURL, "/")
	if _, effURL, ok := domain.ResolveProviderEndpointForRuntime(prov, "codex"); ok && strings.TrimSpace(effURL) != "" {
		upstreamBase = strings.TrimRight(effURL, "/")
	}

	codexEnv := settings.ConfigFor("codex").Env
	upAuth, authErr := p.resolveProviderUpstreamAuth(r.Context(), prov, codexEnv, "codex", "")
	if authErr != nil {
		writeProxyJSONError(w, http.StatusUnauthorized, authErr.Error())
		return
	}

	subPath = "/" + strings.TrimLeft(subPath, "/")
	targetURL := upstreamBase + subPath
	if sq := p.sanitizeForwardQuery(r.URL.RawQuery); sq != "" {
		targetURL += "?" + sq
	}

	buildUpstreamReq := func(ctx context.Context, body io.Reader, stripAcceptEncoding bool, auth resolvedUpstreamAuth) (*http.Request, error) {
		upReq, err := http.NewRequestWithContext(ctx, r.Method, targetURL, body)
		if err != nil {
			return nil, err
		}
		copySafeForwardHeaders(upReq.Header, r.Header)
		if stripAcceptEncoding {
			// Allow Go's http.Transport to negotiate & transparently decompress gzip so
			// error bodies can always be inspected as UTF-8 JSON.
			upReq.Header.Del("Accept-Encoding")
		}
		applyProviderUpstreamAuth(upReq.Header, auth, prov, targetURL)
		return upReq, nil
	}

	doBufferedWithOAuthRetry := func(payload []byte, stripAcceptEncoding bool) (*http.Response, error) {
		upReq, err := buildUpstreamReq(r.Context(), bytes.NewReader(payload), stripAcceptEncoding, upAuth)
		if err != nil {
			return nil, err
		}
		resp, err := p.do(upReq)
		if err != nil {
			return nil, err
		}
		if resp.StatusCode == http.StatusUnauthorized && upAuth.IsOAuth {
			if refreshed, rerr := p.resolveProviderUpstreamAuth(r.Context(), prov, codexEnv, "codex", upAuth.Bearer); rerr == nil && refreshed.Bearer != "" {
				_ = resp.Body.Close()
				upAuth = refreshed
				upReq, err = buildUpstreamReq(r.Context(), bytes.NewReader(payload), stripAcceptEncoding, upAuth)
				if err != nil {
					return nil, err
				}
				return p.do(upReq)
			}
		}
		return resp, nil
	}

	isResponsesPost := r.Method == http.MethodPost && (subPath == "/responses" || subPath == "/v1/responses")
	if !isResponsesPost {
		upReq, err := buildUpstreamReq(r.Context(), r.Body, false, upAuth)
		if err != nil {
			writeProxyJSONError(w, http.StatusBadGateway, err.Error())
			return
		}
		resp, err := p.do(upReq)
		if err != nil {
			writeProxyJSONError(w, http.StatusBadGateway, "upstream Codex provider request failed: "+err.Error())
			return
		}
		if resp.StatusCode == http.StatusUnauthorized && upAuth.IsOAuth && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
			if refreshed, rerr := p.resolveProviderUpstreamAuth(r.Context(), prov, codexEnv, "codex", upAuth.Bearer); rerr == nil && refreshed.Bearer != "" {
				_ = resp.Body.Close()
				upAuth = refreshed
				upReq, err = buildUpstreamReq(r.Context(), r.Body, false, upAuth)
				if err != nil {
					writeProxyJSONError(w, http.StatusBadGateway, err.Error())
					return
				}
				resp, err = p.do(upReq)
				if err != nil {
					writeProxyJSONError(w, http.StatusBadGateway, "upstream Codex provider request failed: "+err.Error())
					return
				}
			}
		}
		defer resp.Body.Close()
		copyResponseHeaders(w.Header(), resp.Header)
		w.WriteHeader(resp.StatusCode)
		streamCopyWithFlush(w, resp.Body)
		return
	}

	raw, err := io.ReadAll(io.LimitReader(r.Body, maxResponsesProxyBodyBytes+1))
	if err != nil {
		writeProxyJSONError(w, http.StatusBadRequest, "failed to read request body: "+err.Error())
		return
	}
	if len(raw) > maxResponsesProxyBodyBytes {
		writeProxyJSONError(w, http.StatusRequestEntityTooLarge, "request body exceeds 64 MiB proxy limit")
		return
	}

	rewritten, stats, rewriteErr := rewriteResponsesToolImagesToUserMessages(raw)
	hasNonStringToolOutput := rewriteErr == nil && stats.RewrittenOutputs > 0

	// Fast path: no multimodal/non-string tool output present -> forward raw bytes untouched.
	if !hasNonStringToolOutput {
		resp, err := doBufferedWithOAuthRetry(raw, false)
		if err != nil {
			writeProxyJSONError(w, http.StatusBadGateway, "upstream Responses request failed: "+err.Error())
			return
		}
		defer resp.Body.Close()
		copyResponseHeaders(w.Header(), resp.Header)
		w.WriteHeader(resp.StatusCode)
		streamCopyWithFlush(w, resp.Body)
		return
	}

	provLabel := strings.TrimSpace(prov.Name)
	if provLabel == "" {
		provLabel = prov.ID
	}
	compatMode := domain.NormalizeCodexToolImageCompat(prov.CodexToolImageCompat)
	proactive := compatMode == domain.CodexToolImageCompatUserMessage ||
		(compatMode == domain.CodexToolImageCompatAuto &&
			(domain.CodexProviderProactiveToolImageCompat(prov, upstreamBase) || p.isResponsesCompatCached(prov.ID, stats.Model)))

	sendPayload := func(payload []byte) (*http.Response, error) {
		return doBufferedWithOAuthRetry(payload, true)
	}

	if proactive {
		resp, err := sendPayload(rewritten)
		if err != nil {
			writeProxyJSONError(w, http.StatusBadGateway, "upstream Responses request failed: "+err.Error())
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode == http.StatusBadRequest || resp.StatusCode == http.StatusUnprocessableEntity {
			errBody, _ := io.ReadAll(io.LimitReader(resp.Body, maxProxyErrorInspectBytes))
			if stats.LiftedImages > 0 && isImageOrSchemaRejection(errBody) {
				writeReadableToolImageError(w, resp.StatusCode, provLabel, compatMode, true, errBody)
				return
			}
			copyResponseHeaders(w.Header(), resp.Header)
			w.WriteHeader(resp.StatusCode)
			_, _ = w.Write(errBody)
			return
		}
		copyResponseHeaders(w.Header(), resp.Header)
		w.WriteHeader(resp.StatusCode)
		streamCopyWithFlush(w, resp.Body)
		return
	}

	// Non-proactive path (`auto` on unknown third-party gateway, or explicit `native`):
	// try the original native Codex payload first.
	resp, err := sendPayload(raw)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, "upstream Responses request failed: "+err.Error())
		return
	}
	if resp.StatusCode != http.StatusBadRequest && resp.StatusCode != http.StatusUnprocessableEntity {
		defer resp.Body.Close()
		copyResponseHeaders(w.Header(), resp.Header)
		w.WriteHeader(resp.StatusCode)
		streamCopyWithFlush(w, resp.Body)
		return
	}

	errBody, _ := io.ReadAll(io.LimitReader(resp.Body, maxProxyErrorInspectBytes))
	errHeaders := resp.Header.Clone()
	errStatus := resp.StatusCode
	_ = resp.Body.Close()

	if !isToolOutputSchemaValidationError(errStatus, errBody) {
		copyResponseHeaders(w.Header(), errHeaders)
		w.WriteHeader(errStatus)
		_, _ = w.Write(errBody)
		return
	}

	if compatMode == domain.CodexToolImageCompatNative {
		writeReadableToolImageError(w, errStatus, provLabel, compatMode, false, errBody)
		return
	}

	// Auto mode fallback: upstream rejected non-string function_call_output -> rewrite & retry once!
	p.markResponsesCompatNeeded(prov.ID, stats.Model)
	retryResp, retryErr := sendPayload(rewritten)
	if retryErr != nil {
		writeProxyJSONError(w, http.StatusBadGateway, "upstream Responses compatibility retry failed: "+retryErr.Error())
		return
	}
	defer retryResp.Body.Close()

	if retryResp.StatusCode == http.StatusBadRequest || retryResp.StatusCode == http.StatusUnprocessableEntity {
		retryBody, _ := io.ReadAll(io.LimitReader(retryResp.Body, maxProxyErrorInspectBytes))
		if stats.LiftedImages > 0 && isImageOrSchemaRejection(retryBody) {
			writeReadableToolImageError(w, retryResp.StatusCode, provLabel, compatMode, true, retryBody)
			return
		}
		copyResponseHeaders(w.Header(), retryResp.Header)
		w.WriteHeader(retryResp.StatusCode)
		_, _ = w.Write(retryBody)
		return
	}

	copyResponseHeaders(w.Header(), retryResp.Header)
	w.WriteHeader(retryResp.StatusCode)
	streamCopyWithFlush(w, retryResp.Body)
}

// rewriteResponsesToolImagesToUserMessages converts any non-string `function_call_output`
// or `custom_tool_call_output` `output` field in a Responses API request into a string,
// while lifting any `input_image` parts into a synthetic `message` (`role: "user"`)
// appended immediately after each contiguous run of tool outputs.
// Normal user/assistant/developer messages (including user message `input_image` parts)
// are preserved verbatim.
func rewriteResponsesToolImagesToUserMessages(raw []byte) ([]byte, responsesToolOutputRewriteStats, error) {
	var stats responsesToolOutputRewriteStats
	var doc map[string]any
	if err := json.Unmarshal(raw, &doc); err != nil || doc == nil {
		return raw, stats, err
	}
	stats.Model = strings.TrimSpace(stringField(doc, "model"))
	input, ok := doc["input"].([]any)
	if !ok || len(input) == 0 {
		return raw, stats, nil
	}

	newInput := make([]any, 0, len(input)+2)
	var pending []toolImageGroup
	flushImages := func() {
		if len(pending) == 0 {
			return
		}
		content := make([]any, 0, len(pending)*2)
		for _, grp := range pending {
			content = append(content, map[string]any{
				"type": "input_text",
				"text": formatLiftedToolImageHeader(grp.callID, len(grp.images)),
			})
			for _, img := range grp.images {
				content = append(content, img.toResponsesPart())
			}
		}
		newInput = append(newInput, map[string]any{
			"type":    "message",
			"role":    "user",
			"content": content,
		})
		pending = nil
	}

	for _, rawItem := range input {
		item, ok := rawItem.(map[string]any)
		if !ok {
			flushImages()
			newInput = append(newInput, rawItem)
			continue
		}
		typ := strings.TrimSpace(stringField(item, "type"))
		if typ != "function_call_output" && typ != "custom_tool_call_output" {
			flushImages()
			newInput = append(newInput, rawItem)
			continue
		}

		callID := stringField(item, "call_id", "id")
		outText, images, wasNonString := splitResponsesToolOutput(callID, item["output"])
		if !wasNonString {
			newInput = append(newInput, rawItem)
			continue
		}

		cloned := make(map[string]any, len(item))
		for k, v := range item {
			cloned[k] = v
		}
		cloned["output"] = outText
		newInput = append(newInput, cloned)
		stats.RewrittenOutputs++
		if len(images) > 0 {
			stats.LiftedImages += len(images)
			pending = append(pending, toolImageGroup{callID: callID, images: images})
		}
	}
	flushImages()

	if stats.RewrittenOutputs == 0 {
		return raw, stats, nil
	}
	doc["input"] = newInput
	encoded, err := json.Marshal(doc)
	if err != nil {
		return raw, stats, err
	}
	return encoded, stats, nil
}

// splitResponsesToolOutput separates text content from image parts inside a
// `function_call_output` / `custom_tool_call_output` `output` value.
// When raw is already a string (or nil), wasNonString is false.
func splitResponsesToolOutput(callID string, raw any) (outputText string, images []responsesToolImage, wasNonString bool) {
	switch v := raw.(type) {
	case nil:
		return "", nil, false
	case string:
		return v, nil, false
	case []any:
		var textParts []string
		for _, part := range v {
			if pm, ok := part.(map[string]any); ok {
				if img, isImg := extractResponsesToolImage(pm); isImg {
					images = append(images, img)
					continue
				}
				pt := strings.ToLower(strings.TrimSpace(stringField(pm, "type")))
				if pt == "input_text" || pt == "output_text" || pt == "text" {
					if txt, has := pm["text"].(string); has && txt != "" {
						textParts = append(textParts, txt)
					}
					continue
				}
			}
			if b, err := json.Marshal(part); err == nil {
				textParts = append(textParts, string(b))
			}
		}
		outputText = strings.Join(textParts, "\n")
		if len(images) > 0 {
			note := formatToolOutputImagePlaceholder(callID, len(images))
			if outputText != "" {
				outputText += "\n" + note
			} else {
				outputText = note
			}
		}
		return outputText, images, true
	default:
		b, err := json.Marshal(raw)
		if err != nil {
			return fmt.Sprint(raw), nil, true
		}
		return string(b), nil, true
	}
}

func extractResponsesToolImage(pm map[string]any) (responsesToolImage, bool) {
	pt := strings.ToLower(strings.TrimSpace(stringField(pm, "type")))
	switch pt {
	case "input_image", "image_url":
		img := responsesToolImage{
			ImageURL: stringField(pm, "image_url", "url"),
			FileID:   stringField(pm, "file_id"),
			Detail:   stringField(pm, "detail"),
		}
		if img.ImageURL == "" {
			if nested, ok := pm["image_url"].(map[string]any); ok {
				img.ImageURL = stringField(nested, "url")
				if img.Detail == "" {
					img.Detail = stringField(nested, "detail")
				}
			}
		}
		if img.ImageURL == "" && img.FileID == "" {
			return responsesToolImage{}, false
		}
		return img, true
	case "image":
		if src, ok := pm["source"].(map[string]any); ok {
			srcType := strings.ToLower(strings.TrimSpace(stringField(src, "type")))
			if srcType == "base64" {
				data := stringField(src, "data")
				mediaType := stringField(src, "media_type")
				if mediaType == "" {
					mediaType = "image/png"
				}
				if data != "" {
					return responsesToolImage{
						ImageURL: "data:" + mediaType + ";base64," + data,
						Detail:   stringField(pm, "detail"),
					}, true
				}
			} else if u := stringField(src, "url"); u != "" {
				return responsesToolImage{ImageURL: u, Detail: stringField(pm, "detail")}, true
			}
		}
		if u := stringField(pm, "image_url", "url"); u != "" {
			return responsesToolImage{ImageURL: u, Detail: stringField(pm, "detail")}, true
		}
		return responsesToolImage{}, false
	default:
		return responsesToolImage{}, false
	}
}

func formatToolOutputImagePlaceholder(callID string, count int) string {
	noun := "image"
	if count != 1 {
		noun = "images"
	}
	if strings.TrimSpace(callID) != "" {
		return fmt.Sprintf("Attached %d %s from tool output (%s) in the following user message.", count, noun, callID)
	}
	return fmt.Sprintf("Attached %d %s from tool output in the following user message.", count, noun)
}

func formatLiftedToolImageHeader(callID string, count int) string {
	noun := "Image"
	if count != 1 {
		noun = "Images"
	}
	if strings.TrimSpace(callID) != "" {
		return fmt.Sprintf("[%s returned by tool call %s]", noun, callID)
	}
	return fmt.Sprintf("[%s returned by tool output]", noun)
}

func isToolOutputSchemaValidationError(status int, body []byte) bool {
	if status != http.StatusBadRequest && status != http.StatusUnprocessableEntity {
		return false
	}
	low := strings.ToLower(extractUpstreamErrorSummary(body))
	if low == "" {
		low = strings.ToLower(string(body))
	}
	mentionsOutput := strings.Contains(low, "function_call_output") ||
		strings.Contains(low, "custom_tool_call_output") ||
		strings.Contains(low, "/output") ||
		strings.Contains(low, ".output") ||
		strings.Contains(low, `"output"`) ||
		strings.Contains(low, "'output'") ||
		strings.Contains(low, "output:")
	if !mentionsOutput {
		return false
	}
	for _, kw := range []string{
		"must be string",
		"must be a string",
		"expected string",
		"not a string",
		"validation failed",
		"anyof",
		"oneof",
		"schema",
		"invalid type",
		"invalid_type",
		"input_image",
		"not supported",
		"unsupported",
	} {
		if strings.Contains(low, kw) {
			return true
		}
	}
	return false
}

func isImageOrSchemaRejection(body []byte) bool {
	low := strings.ToLower(extractUpstreamErrorSummary(body))
	if low == "" {
		low = strings.ToLower(string(body))
	}
	for _, kw := range []string{
		"input_image",
		"image_url",
		"image",
		"vision",
		"multimodal",
		"validation failed",
		"schema",
		"anyof",
		"must be string",
		"unsupported",
		"not supported",
	} {
		if strings.Contains(low, kw) {
			return true
		}
	}
	return false
}

func extractUpstreamErrorSummary(body []byte) string {
	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		return ""
	}
	var doc map[string]any
	if json.Unmarshal(trimmed, &doc) == nil && doc != nil {
		if errObj, ok := doc["error"].(map[string]any); ok {
			if msg := strings.TrimSpace(stringField(errObj, "message", "detail")); msg != "" {
				return truncateErrorDetail(msg)
			}
		}
		if msg := strings.TrimSpace(stringField(doc, "error", "message", "detail")); msg != "" {
			return truncateErrorDetail(msg)
		}
	}
	return truncateErrorDetail(string(trimmed))
}

func truncateErrorDetail(s string) string {
	s = strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
	const maxLen = 400
	if len(s) > maxLen {
		return s[:maxLen] + "..."
	}
	return s
}

func writeReadableToolImageError(w http.ResponseWriter, status int, provName string, mode domain.CodexToolImageCompatMode, attemptedRewrite bool, rawUpstream []byte) {
	detail := extractUpstreamErrorSummary(rawUpstream)
	var msg, code string
	if attemptedRewrite {
		code = "kephal_tool_image_unsupported"
		msg = fmt.Sprintf(
			"Responses gateway %q rejected image tool output (e.g. view_image) even after Kephal moved the image into a follow-up user message. The selected model or gateway may not support image inputs on this endpoint.",
			provName,
		)
	} else {
		code = "kephal_tool_output_schema_incompatible"
		msg = fmt.Sprintf(
			"Responses gateway %q rejected multimodal function_call_output (e.g. view_image) while Codex tool-image compatibility is set to %q. Switch the provider's Codex tool-image compatibility to Auto or User message in Settings -> Model Providers.",
			provName, string(mode),
		)
	}
	if detail != "" {
		msg += " Upstream error: " + detail
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(map[string]any{
		"error": map[string]any{
			"message": msg,
			"type":    "invalid_request_error",
			"code":    code,
		},
	})
}
