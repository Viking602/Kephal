package ui

import (
	_ "embed"
	"strings"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	ailogo "github.com/yldm-tech/ai-logo/mygo"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

//go:embed brand/kephal-mac-512.png
var kephalMacDockIconPNG []byte

//go:embed brand/kephal-win-256.png
var kephalWinAppIconPNG []byte

// Kephal v6 ("创世涡心") monochrome currentColor mark (Strategy A) for small / monochrome contexts.
var kephalBrandIcon = ui.MustParseSVG([]byte(
	`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50" width="32" height="16">` +
		`<path d="` + kephalV6SmLoopPath + `" fill="currentColor" fill-rule="evenodd"/>` +
		`<path d="` + kephalV6SmStarPath + `" fill="currentColor"/>` +
		`</svg>`,
))

var githubBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z"/></svg>`))

var opencodeBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor" fill-rule="evenodd"><path d="M16 6H8v12h8V6zm4 16H4V2h16v20z"/></svg>`))

var piBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M4.25 5.5C3.56 5.5 3 6.06 3 6.75S3.56 8 4.25 8h2.5v8.25c0 1.24-.56 1.85-1.15 2.15a1.25 1.25 0 0 0 .56 2.37c1.95 0 3.09-1.56 3.09-4.52V8h5.5v8.35c0 2.42 1.32 3.9 3.35 3.9 1.15 0 2.08-.46 2.6-.96a1.25 1.25 0 1 0-1.72-1.81c-.21.2-.48.32-.88.32-.55 0-.85-.41-.85-1.45V8h2.5c.69 0 1.25-.56 1.25-1.25S20.44 5.5 19.75 5.5H4.25z"/></svg>`))

var dimBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M12 2.5 20.5 7.25v9.5L12 21.5l-8.5-4.75v-9.5L12 2.5zm0 2.3L5.5 8.43v7.14L12 19.2l6.5-3.63V8.43L12 4.8zm0 3.2 4 2.25v3.5L12 16l-4-2.25v-3.5L12 8z"/></svg>`))

var magpieBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M21 5.5 16.2 7c-.8-1.4-2.4-2.2-4.1-2-1.8.2-3.3 1.5-3.8 3.3l-5.3 8.9 4.9-2.1 2.5 3.4 2.2-4.4 4.1 1.3c1-.9 1.6-2.3 1.4-3.7l2.9-6.2zm-7.8 2.3a1 1 0 1 1 0 2 1 1 0 0 1 0-2z"/></svg>`))

// Official Reflection AI ○● brand mark (Beam models), tuned for crisp legibility at 14-18px.
var reflectionBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor" fill-rule="evenodd"><path d="M6.25 6.75a5.25 5.25 0 1 0 0 10.5 5.25 5.25 0 0 0 0-10.5Zm0 1.8a3.45 3.45 0 1 1 0 6.9 3.45 3.45 0 0 1 0-6.9ZM17.75 6.75a5.25 5.25 0 1 0 0 10.5 5.25 5.25 0 0 0 0-10.5Z"/></svg>`))

// Official Subquadratic (SubQ Savant) 5-square geometric brand mark.
var subqBrandColorIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect width="16" height="16" fill="#FFE237"/><rect x="16" y="16" width="16" height="16" fill="#999489"/><rect x="32" width="16" height="16" fill="#EB521E"/><rect y="32" width="16" height="16" fill="#3F7D31"/><rect x="32" y="32" width="16" height="16" fill="#0834BC"/></svg>`))

var subqBrandMonoIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48" fill="currentColor"><rect width="16" height="16"/><rect x="16" y="16" width="16" height="16"/><rect x="32" width="16" height="16"/><rect y="32" width="16" height="16"/><rect x="32" y="32" width="16" height="16"/></svg>`))

// Official Thinking Machines Lab corner-frame mark (Inkling models).
var thinkingMachinesBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><path d="M3 3h5v2H5v3H3V3zm13 0h5v5h-2V5h-3V3zM3 16h2v3h3v2H3v-5zm16 0h2v5h-5v-2h3v-3z"/></svg>`))

// Official Writer geometric W mark (Palmyra models).
var writerBrandIcon = ui.MustParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="-4 -1 38 38" fill="currentColor"><path d="M4.75 34.96 1 0h6.84l1.96 22.06L11.75 0h6.52l1.87 22.06L22.02 0h6.93l-3.83 34.96h-8.39l-1.75-16.85-1.67 16.85H4.75Z"/></svg>`))

// genericNonBrandSegments prevents common routing/grouping words that happen to
// coincide with unrelated icons in ai-logo (e.g. "go", "max", "mcp", "medium",
// "neon", "swift", "arc", "pulse") from being misidentified as a vendor logo.
var genericNonBrandSegments = map[string]struct{}{
	"accounts": {}, "agent": {}, "agents": {}, "alpha": {}, "api": {}, "arc": {},
	"audio": {}, "auto": {}, "base": {}, "beta": {}, "chat": {}, "cloud": {},
	"code": {}, "contributor": {}, "core": {}, "custom": {}, "default": {},
	"dev": {}, "edge": {}, "embed": {}, "embedding": {}, "fast": {}, "flash": {},
	"free": {}, "gateway": {}, "go": {}, "group": {}, "hub": {}, "image": {},
	"lab": {}, "labs": {}, "large": {}, "latest": {}, "lite": {}, "local": {},
	"main": {}, "max": {}, "mcp": {}, "medium": {}, "mini": {}, "model": {},
	"models": {}, "nano": {}, "neon": {}, "open": {}, "org": {}, "plus": {},
	"preview": {}, "pro": {}, "prod": {}, "pulse": {}, "rerank": {}, "router": {},
	"search": {}, "small": {}, "stable": {}, "stage": {}, "stealth": {},
	"super": {}, "swift": {}, "team": {}, "test": {}, "text": {}, "tiny": {},
	"tool": {}, "tools": {}, "turbo": {}, "ultra": {}, "user": {}, "video": {},
	"vision": {}, "work": {},
}

// knownProviderBrandSlug maps explicitly recognized runtime/provider/org IDs to
// their canonical brand logo slug, returning "" for unrecognized/generic names
// (such as "custom", "group", "pro", or arbitrary path segments).
func knownProviderBrandSlug(id string) string {
	norm := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(id)), "prov:")
	norm = strings.TrimPrefix(norm, "~")
	norm = strings.TrimPrefix(norm, "@")
	if norm == "" {
		return ""
	}
	if desc, ok := domain.RuntimeByID(norm); ok && strings.TrimSpace(desc.LogoSlug) != "" {
		return strings.ToLower(strings.TrimSpace(desc.LogoSlug))
	}
	if norm == "magpie" || norm == "magpie-gateway" || strings.HasPrefix(norm, "magpie-") {
		return "magpie"
	}
	if norm == "opencode" || norm == "open code" || strings.HasPrefix(norm, "opencode-") {
		return "opencode"
	}
	if norm == "anthropic-compat" || norm == "custom-anthropic" || strings.HasPrefix(norm, "anthropic-") {
		return "claude"
	}
	if strings.HasPrefix(norm, "deepseek") {
		return "deepseek"
	}
	if norm == "zhipu" || norm == "zhipuai" || norm == "zai" || norm == "z-ai" || norm == "zai-org" || norm == "bigmodel" || norm == "chatglm" ||
		strings.HasPrefix(norm, "zhipu-") || strings.HasPrefix(norm, "glm") {
		return "zhipu"
	}
	if norm == "kimi" || norm == "moonshotai" || strings.HasPrefix(norm, "kimi-") || strings.HasPrefix(norm, "moonshot") {
		return "kimi"
	}
	if norm == "minimax" || norm == "minimaxai" || strings.HasPrefix(norm, "minimax-") {
		return "minimax"
	}
	if norm == "qwen" || norm == "alibaba" || norm == "alibabacloud" || norm == "tongyi" ||
		strings.HasPrefix(norm, "alibaba-") || strings.HasPrefix(norm, "qwen-") || strings.HasPrefix(norm, "dashscope") || strings.HasPrefix(norm, "bailian") {
		return "qwen"
	}
	if norm == "doubao" || norm == "bytedance-seed" || strings.HasPrefix(norm, "doubao-") {
		return "doubao"
	}
	if norm == "volcengine" || strings.HasPrefix(norm, "volc") || strings.HasPrefix(norm, "ark") {
		return "volcengine"
	}
	if norm == "bytedance" || norm == "byteplus" || strings.HasPrefix(norm, "bytedance-") {
		return "bytedance"
	}
	if norm == "hunyuan" || strings.HasPrefix(norm, "hunyuan-") {
		return "hunyuan"
	}
	if norm == "tencent" || norm == "tencentcloud" || strings.HasPrefix(norm, "tencent-") {
		return "tencent"
	}
	if norm == "longcat" || norm == "meituan-longcat" || strings.HasPrefix(norm, "longcat-") {
		return "longcat"
	}
	if norm == "meituan" || strings.HasPrefix(norm, "meituan-") {
		return "meituan"
	}
	if norm == "xiaomi" || norm == "xiaomimimo" || strings.HasPrefix(norm, "xiaomi-") {
		return "xiaomi"
	}
	if norm == "stepfun" || strings.HasPrefix(norm, "stepfun-") {
		return "stepfun"
	}
	if norm == "reflection" || norm == "reflection-ai" || strings.HasPrefix(norm, "reflection-") {
		return "reflection"
	}
	if norm == "subq" || norm == "subquadratic" || strings.HasPrefix(norm, "subq-") {
		return "subq"
	}
	if norm == "thinkingmachines" || norm == "thinking-machines" {
		return "thinkingmachines"
	}
	if norm == "writer" {
		return "writer"
	}
	if norm == "aion" || norm == "aion-labs" || norm == "aionlabs" {
		return "aionlabs"
	}
	if norm == "poolside" {
		return "poolside"
	}
	if norm == "alephalpha" || norm == "aleph-alpha" {
		return "alephalpha"
	}
	if norm == "baai" {
		return "baai"
	}
	if norm == "huawei" || norm == "huaweicloud" || strings.HasPrefix(norm, "huawei-") {
		return "huawei"
	}
	if norm == "inference" || norm == "inference-net" {
		return "inference"
	}
	if norm == "meta" || norm == "meta-llama" || norm == "meta-models" || norm == "metaai" || strings.HasPrefix(norm, "meta-") {
		return "meta"
	}
	if norm == "inclusionai" || norm == "bailing" || norm == "antgroup" || norm == "ant-group" {
		return "antgroup"
	}
	if norm == "wenxin" || norm == "baidu" || norm == "baiducloud" || norm == "qianfan" || norm == "paddlepaddle" || strings.HasPrefix(norm, "baidu-") {
		return "wenxin"
	}
	if norm == "spark" || norm == "xfyun" || norm == "iflytek" || norm == "sparkdesk" {
		return "spark"
	}
	if norm == "baichuan" || strings.HasPrefix(norm, "baichuan-") {
		return "baichuan"
	}
	if norm == "yi" || norm == "01-ai" || norm == "01ai" || norm == "zeroone" {
		return "yi"
	}
	if norm == "internlm" || norm == "shanghai-ai-lab" {
		return "internlm"
	}
	if norm == "sensenova" || norm == "sensetime" {
		return "sensenova"
	}
	if norm == "skywork" || norm == "kunlun" {
		return "skywork"
	}
	if norm == "tiangong" {
		return "tiangong"
	}
	if norm == "kwaipilot" || norm == "kwaikat" || norm == "kuaishou" {
		return "kwaipilot"
	}
	if norm == "kling" || norm == "klingai" {
		return "kling"
	}
	if norm == "hailuo" {
		return "hailuo"
	}
	if norm == "vidu" {
		return "vidu"
	}
	if norm == "jimeng" {
		return "jimeng"
	}
	if norm == "groq" || strings.HasPrefix(norm, "groq-") {
		return "groq"
	}
	if norm == "mistral" || norm == "mistralai" || strings.HasPrefix(norm, "mistral-") {
		return "mistral"
	}
	if norm == "lmstudio" || strings.HasPrefix(norm, "lmstudio-") || strings.HasPrefix(norm, "lm-studio") {
		return "lmstudio"
	}
	if norm == "vllm" || strings.HasPrefix(norm, "vllm-") {
		return "vllm"
	}
	if norm == "newapi" || norm == "oneapi" || strings.HasPrefix(norm, "newapi-") || strings.HasPrefix(norm, "oneapi-") || strings.HasPrefix(norm, "new-api") || strings.HasPrefix(norm, "one-api") {
		return "newapi"
	}
	if norm == "together" || norm == "togetherai" || strings.HasPrefix(norm, "together-") {
		return "together"
	}
	if norm == "fireworks" || norm == "fireworks-ai" || strings.HasPrefix(norm, "fireworks-") {
		return "fireworks"
	}
	if norm == "perplexity" || strings.HasPrefix(norm, "perplexity-") {
		return "perplexity"
	}
	if norm == "azure" || strings.HasPrefix(norm, "azure-") {
		return "azure"
	}
	if norm == "microsoft" || strings.HasPrefix(norm, "microsoft-") {
		return "microsoft"
	}
	if norm == "bedrock" || norm == "amazon-bedrock" || norm == "aws-bedrock" || strings.HasPrefix(norm, "bedrock-") {
		return "bedrock"
	}
	if norm == "aws" || norm == "amazon" || norm == "amazon-fmr" || strings.HasPrefix(norm, "aws-") {
		return "aws"
	}
	if norm == "nova" {
		return "nova"
	}
	if norm == "vertex" || norm == "vertexai" || norm == "google-vertex" || strings.HasPrefix(norm, "vertex-") || strings.HasPrefix(norm, "google-vertex-") {
		return "vertexai"
	}
	if norm == "nvidia" || strings.HasPrefix(norm, "nvidia-") {
		return "nvidia"
	}
	if norm == "ibm" || norm == "ibm-granite" || norm == "watsonx" || strings.HasPrefix(norm, "ibm-") {
		return "ibm"
	}
	if norm == "cohere" || norm == "coherelabs" || strings.HasPrefix(norm, "cohere-") {
		return "cohere"
	}
	if norm == "aya" {
		return "aya"
	}
	if norm == "arcee" || norm == "arcee-ai" || strings.HasPrefix(norm, "arcee-") {
		return "arcee"
	}
	if norm == "ai2" || norm == "allenai" {
		return "ai2"
	}
	if norm == "ai21" || strings.HasPrefix(norm, "ai21-") {
		return "ai21"
	}
	if norm == "inception" || strings.HasPrefix(norm, "inception-") {
		return "inception"
	}
	if norm == "liquid" || strings.HasPrefix(norm, "liquid-") {
		return "liquid"
	}
	if norm == "upstage" || strings.HasPrefix(norm, "upstage-") {
		return "upstage"
	}
	if norm == "lg" || norm == "lgai" || strings.HasPrefix(norm, "lg-") {
		return "lg"
	}
	if norm == "naver" || strings.HasPrefix(norm, "naver-") {
		return "naver"
	}
	if norm == "tii" || norm == "tiiuae" {
		return "tii"
	}
	if norm == "nousresearch" || norm == "nous" {
		return "nousresearch"
	}
	if norm == "databricks" || strings.HasPrefix(norm, "databricks-") {
		return "databricks"
	}
	if norm == "dbrx" {
		return "dbrx"
	}
	if norm == "snowflake" || strings.HasPrefix(norm, "snowflake-") {
		return "snowflake"
	}
	if norm == "inflection" || strings.HasPrefix(norm, "inflection-") {
		return "inflection"
	}
	if norm == "cerebras" || strings.HasPrefix(norm, "cerebras-") {
		return "cerebras"
	}
	if norm == "custom-responses" || strings.HasPrefix(norm, "openai-") {
		return "openai"
	}
	if strings.HasPrefix(norm, "openrouter-") {
		return "openrouter"
	}
	if norm == "siliconcloud" || strings.HasPrefix(norm, "siliconflow-") {
		return "siliconcloud"
	}
	if strings.HasPrefix(norm, "ollama-") {
		return "ollama"
	}
	if norm == "gemma" || strings.HasPrefix(norm, "gemma-") {
		return "gemma"
	}
	if strings.HasPrefix(norm, "google-") || strings.HasPrefix(norm, "gemini-") {
		return "gemini"
	}
	if norm == "x-ai" || norm == "spacexai" || strings.HasPrefix(norm, "xai-") || strings.HasPrefix(norm, "grok-") {
		return "grok"
	}
	switch norm {
	case "codex", "openai", "openai-codex", "chatgpt":
		return "openai"
	case "claude", "claude code", "claudecode", "anthropic":
		return "claude"
	case "gemini", "google":
		return "gemini"
	case "xai", "grok":
		return "grok"
	case "openrouter":
		return "openrouter"
	case "siliconflow":
		return "siliconcloud"
	case "ollama":
		return "ollama"
	case "agy", "antigravity":
		return "antigravity"
	case "pi", "pi-coding-agent":
		return "pi"
	case "dim", "dimcode", "dimagent", "dima":
		return "dim"
	case "chrome":
		return "chrome"
	case "git":
		return "git"
	case "deepinfra", "hyperbolic", "nebius", "sambanova", "huggingface", "cloudflare", "workersai", "vercel", "poe",
		"morph", "relace", "venice", "dolphin", "flux", "bfl", "stability", "voyage", "jina", "elevenlabs",
		"fishaudio", "assemblyai", "suno", "udio", "sora", "nanobanana", "happyhorse", "recraft", "ideogram",
		"runway", "luma", "pika", "midjourney", "topazlabs", "rwkv", "apple", "amd", "intel", "sap",
		"aihubmix", "zenmux", "baseten", "friendli", "featherless", "modelscope", "qiniu", "ppio", "ai302",
		"digitalocean", "crusoe", "scaleway", "vultr", "hetzner", "submodel", "atlascloud", "fal", "replicate",
		"anyscale", "unsloth", "github", "githubcopilot", "gitlab", "cline", "kilocode", "roocode", "cursor",
		"windsurf", "trae", "kiro", "qoder", "amp", "devin", "goose":
		return norm
	case "black-forest-labs":
		return "bfl"
	case "runwayml":
		return "runway"
	case "lumalabs":
		return "luma"
	case "ideogramai":
		return "ideogram"
	case "topazlabs-co":
		return "topazlabs"
	case "fish-audio":
		return "fishaudio"
	case "cognitivecomputations", "dphn":
		return "dolphin"
	case "fal-ai":
		return "fal"
	case "featherless-ai":
		return "featherless"
	case "qiniu-ai":
		return "qiniu"
	case "302ai":
		return "ai302"
	case "novita", "novita-ai":
		return "novita"
	case "amd-tokenlab":
		return "amd"
	case "sap-ai-core":
		return "sap"
	case "github-copilot", "copilot":
		return "githubcopilot"
	case "github-models":
		return "github"
	case "cline-pass":
		return "cline"
	case "cloudflare-workers-ai", "cloudflare-ai-gateway":
		return "cloudflare"
	default:
		return ""
	}
}

// autoAILogoOrgSlug safely matches future/unlisted org path segments directly
// against the embedded ai-logo library while rejecting generic non-brand words.
func autoAILogoOrgSlug(seg string) string {
	norm := strings.TrimPrefix(strings.TrimPrefix(strings.ToLower(strings.TrimSpace(seg)), "~"), "@")
	if len(norm) < 4 {
		return ""
	}
	if _, blocked := genericNonBrandSegments[norm]; blocked {
		return ""
	}
	candidates := []string{norm}
	if compact := strings.ReplaceAll(strings.ReplaceAll(norm, "-", ""), "_", ""); compact != norm && len(compact) >= 4 {
		if _, blocked := genericNonBrandSegments[compact]; !blocked {
			candidates = append(candidates, compact)
		}
	}
	for _, cand := range candidates {
		if svg, _ := ailogo.Parse(cand, ailogo.Mono); svg != nil {
			return cand
		}
	}
	return ""
}

func aiBrandSlug(id string) string {
	if slug := knownProviderBrandSlug(id); slug != "" {
		return slug
	}
	return strings.TrimPrefix(strings.ToLower(strings.TrimSpace(id)), "prov:")
}

func hasBrandLogo(id string) bool {
	slug := aiBrandSlug(id)
	if slug == "" {
		return false
	}
	svg, _ := brandSVG(slug, true)
	return svg != nil
}

// agentTileBadge renders the signature per-agent square rounded tile (R-12, R-13, R-14):
// distinct tile background + border (rainbow gradient rim for AGY) + official logo or
// 1-2 letter monogram badge when no brand logo exists.
func agentTileBadge(runtimeID string, dark bool, size float32, glow bool) ui.Element {
	spec := agentColors(runtimeID, dark)
	rad := size * 0.30
	iconSz := size * 0.62
	attrs := []s.Attr{
		s.Width(size), s.Height(size),
		s.Radius(rad), s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
	}
	if !spec.RainbowRim {
		attrs = append(attrs, s.Background(spec.Tile), s.BorderWidth(1), s.BorderColor(spec.Acc2.Alpha(0.53)))
	}
	if glow {
		attrs = append(attrs, s.Shadow(s.BoxShadow{Blur: 8, Color: spec.Acc2.Alpha(0.22)}))
	}
	box := ui.Box().Style(attrs...)
	if spec.RainbowRim {
		box.Draw(func(pt *ui.Painter, r ui.Rect) {
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 135,
				Stops: []ui.GradientStop{
					{Color: s.Hex("#4285F4"), At: 0},
					{Color: s.Hex("#A142F4"), At: 0.5},
					{Color: s.Hex("#F4B400"), At: 1},
				},
			}, rad)
			inner := ui.Rect{X: r.X + 1, Y: r.Y + 1, W: max(float32(0), r.W-2), H: max(float32(0), r.H-2)}
			pt.Fill(inner, spec.Tile, max(float32(0), rad-1))
		})
	}
	return box.Children(func() {
		if hasBrandLogo(runtimeID) {
			runtimeLogoTinted(runtimeID, iconSz, spec.LogoMono)
			return
		}
		// Fallback monogram badge when an agent has no logo (R-12)
		name := runtimeName(runtimeID)
		if name == "" {
			name = runtimeID
		}
		fs := size * 0.50
		if fs < 8 {
			fs = 8
		}
		ui.Text(monogramLetters(name)).Style(s.FontSize(fs), s.FontWeight(750), s.TextColor(spec.Acc), s.SingleLine(true))
	})
}

// hasModelTokenPrefix reports whether leaf starts with prefix followed by end of
// string, a digit, or a common model-ID delimiter ('-', '_', '.', ':', ' ').
// This lets short prefixes like "hy", "step", "yi", "phi", "beam", "ling",
// "ring", "o1", "o3", "o4" match real model IDs ("hy4", "hy4-flash", "step-5")
// without false positives on unrelated words ("hydrogen", "stepping-stone").
func hasModelTokenPrefix(leaf, prefix string) bool {
	if !strings.HasPrefix(leaf, prefix) {
		return false
	}
	if len(leaf) == len(prefix) {
		return true
	}
	b := leaf[len(prefix)]
	return (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.' || b == ':' || b == ' '
}

// stripDotVendorPrefix peels Bedrock-style cross-region and dot-delimited
// vendor prefixes off a model leaf (e.g. "global.openai.gpt-5.6-sol" ->
// subLeaf="gpt-5.6-sol", vendor="openai"; "us.writer.palmyra-x5-v1:0" ->
// subLeaf="palmyra-x5-v1:0", vendor="writer").
func stripDotVendorPrefix(leaf string) (subLeaf, vendor string) {
	cur := leaf
	for {
		i := strings.IndexByte(cur, '.')
		if i <= 0 || i >= len(cur)-1 {
			return cur, vendor
		}
		head := cur[:i]
		switch head {
		case "global", "us", "us-gov", "eu", "ap", "apac", "ca", "jp", "au", "system", "ai":
			cur = cur[i+1:]
			continue
		case "openai", "anthropic", "amazon", "meta", "mistral", "cohere",
			"writer", "deepseek", "google", "qwen", "nvidia", "ai21", "stability":
			vendor = head
			cur = cur[i+1:]
			continue
		default:
			return cur, vendor
		}
	}
}

func modelBrandSlug(runtimeID, model string) string {
	raw := strings.ToLower(strings.TrimSpace(model))
	if raw == "" {
		return aiBrandSlug(runtimeID)
	}
	parts := strings.Split(raw, "/")
	nonEmpty := make([]string, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p != "" {
			nonEmpty = append(nonEmpty, p)
		}
	}
	if len(nonEmpty) == 0 {
		return aiBrandSlug(runtimeID)
	}
	leaf := strings.TrimPrefix(nonEmpty[len(nonEmpty)-1], "~")
	provs := nonEmpty[:len(nonEmpty)-1]
	if subLeaf, dotVendor := stripDotVendorPrefix(leaf); subLeaf != leaf {
		leaf = subLeaf
		if dotVendor != "" {
			provs = append(provs, dotVendor)
		}
	}

	// Pass 1: Identify the model's own brand family from the model leaf ID first,
	// so multi-vendor gateways (OpenCode Go, OpenRouter, SiliconFlow, Magpie,
	// Tencent TokenHub, Vertex, Bedrock, etc.) always show the model's real logo.
	switch {
	case strings.Contains(raw, "orchestrator"):
		return "antigravity"
	case strings.Contains(leaf, "nemotron"):
		return "nvidia"
	case hasModelTokenPrefix(leaf, "sora"):
		return "sora"
	case hasModelTokenPrefix(leaf, "gpt"), strings.Contains(leaf, "-gpt"), strings.HasPrefix(leaf, "openai-"),
		hasModelTokenPrefix(leaf, "o1"), hasModelTokenPrefix(leaf, "o3"), hasModelTokenPrefix(leaf, "o4"),
		strings.Contains(leaf, "codex"), strings.Contains(leaf, "chatgpt"),
		strings.HasPrefix(leaf, "dall-e"), strings.Contains(leaf, "whisper"),
		strings.HasPrefix(leaf, "text-embedding-3"), strings.HasPrefix(leaf, "text-embedding-ada"),
		hasModelTokenPrefix(leaf, "davinci"), hasModelTokenPrefix(leaf, "babbage"):
		return "openai"
	case strings.Contains(leaf, "claude"),
		hasModelTokenPrefix(leaf, "sonnet"), strings.Contains(leaf, "-sonnet-"), strings.HasSuffix(leaf, "-sonnet"),
		hasModelTokenPrefix(leaf, "opus"), strings.Contains(leaf, "-opus-"), strings.HasSuffix(leaf, "-opus"),
		hasModelTokenPrefix(leaf, "haiku"), strings.Contains(leaf, "-haiku-"), strings.HasSuffix(leaf, "-haiku"),
		hasModelTokenPrefix(leaf, "fable"), strings.Contains(leaf, "-fable-"), strings.HasSuffix(leaf, "-fable"):
		return "claude"
	case strings.Contains(leaf, "nano-banana"), strings.Contains(leaf, "nanobanana"):
		return "nanobanana"
	case strings.Contains(leaf, "gemma"):
		return "gemma"
	case strings.Contains(leaf, "gemini"), hasModelTokenPrefix(leaf, "imagen"), hasModelTokenPrefix(leaf, "veo"),
		hasModelTokenPrefix(leaf, "lyria"), hasModelTokenPrefix(leaf, "palm"), strings.HasPrefix(leaf, "deep-research"),
		strings.HasPrefix(leaf, "text-embedding-00"), strings.HasPrefix(leaf, "text-multilingual-embedding"),
		hasModelTokenPrefix(leaf, "embedding-00"):
		return "gemini"
	case strings.Contains(leaf, "deepseek"), hasModelTokenPrefix(leaf, "dsv3"), hasModelTokenPrefix(leaf, "dsv4"),
		hasModelTokenPrefix(leaf, "ds-v3"), hasModelTokenPrefix(leaf, "ds-v4"):
		return "deepseek"
	case strings.Contains(leaf, "happyhorse"):
		return "happyhorse"
	case strings.Contains(leaf, "qwen"), hasModelTokenPrefix(leaf, "qwq"), hasModelTokenPrefix(leaf, "qvq"),
		strings.Contains(leaf, "tongyi"), strings.Contains(leaf, "wanx"), hasModelTokenPrefix(leaf, "wan"),
		hasModelTokenPrefix(leaf, "gte"):
		return "qwen"
	case strings.Contains(leaf, "grok"):
		return "grok"
	case hasModelTokenPrefix(leaf, "dolphin"):
		return "dolphin"
	case strings.Contains(leaf, "mistral"), strings.Contains(leaf, "mixtral"), strings.Contains(leaf, "devstral"),
		strings.Contains(leaf, "codestral"), strings.Contains(leaf, "ministral"), strings.Contains(leaf, "magistral"),
		strings.Contains(leaf, "pixtral"), strings.Contains(leaf, "voxtral"), strings.Contains(leaf, "mathstral"):
		return "mistral"
	case strings.Contains(leaf, "kimi"), strings.Contains(leaf, "moonshot"):
		return "kimi"
	case strings.Contains(leaf, "hailuo"):
		return "hailuo"
	case strings.Contains(leaf, "minimax"), hasModelTokenPrefix(leaf, "abab"):
		return "minimax"
	case strings.Contains(leaf, "glm"), strings.Contains(leaf, "codegeex"), strings.Contains(leaf, "cogview"),
		strings.Contains(leaf, "cogvideo"):
		return "zhipu"
	case strings.Contains(leaf, "hunyuan"), hasModelTokenPrefix(leaf, "hy"):
		return "hunyuan"
	case strings.Contains(leaf, "longcat"):
		return "longcat"
	case hasModelTokenPrefix(leaf, "mimo"), strings.Contains(leaf, "-mimo"), strings.Contains(leaf, "_mimo"):
		return "xiaomi"
	case strings.Contains(leaf, "stepfun"), strings.Contains(leaf, "stepaudio"), hasModelTokenPrefix(leaf, "step"):
		return "stepfun"
	case strings.Contains(leaf, "jimeng"):
		return "jimeng"
	case strings.Contains(leaf, "seedance"), strings.Contains(leaf, "seedream"), strings.Contains(leaf, "ui-tars"):
		return "bytedance"
	case strings.Contains(leaf, "doubao"), strings.Contains(leaf, "dola-seed"), hasModelTokenPrefix(leaf, "seed"):
		return "doubao"
	case hasModelTokenPrefix(leaf, "aion"), strings.Contains(leaf, "aion-labs"):
		return "aionlabs"
	case strings.Contains(leaf, "deephermes"), hasModelTokenPrefix(leaf, "hermes"), strings.Contains(leaf, "-hermes"),
		hasModelTokenPrefix(leaf, "nous"):
		return "nousresearch"
	case strings.Contains(leaf, "perplexity"), hasModelTokenPrefix(leaf, "sonar"), strings.Contains(leaf, "-sonar"),
		hasModelTokenPrefix(leaf, "pplx"), strings.Contains(leaf, "r1-1776"):
		return "perplexity"
	case strings.Contains(leaf, "olmo"), strings.Contains(leaf, "molmo"), strings.Contains(leaf, "olmocr"),
		hasModelTokenPrefix(leaf, "tulu"), strings.Contains(leaf, "-tulu"):
		return "ai2"
	case strings.Contains(leaf, "muse-spark"), strings.Contains(leaf, "muse-ember"), strings.Contains(leaf, "muse-wonder"),
		strings.Contains(leaf, "muse-glimmer"), hasModelTokenPrefix(leaf, "muse"), strings.Contains(leaf, "llama"):
		return "meta"
	case hasModelTokenPrefix(leaf, "beam"), strings.Contains(leaf, "reflection"):
		return "reflection"
	case strings.Contains(leaf, "subq"), hasModelTokenPrefix(leaf, "savant"):
		return "subq"
	case hasModelTokenPrefix(leaf, "inkling"), strings.Contains(leaf, "thinkingmachines"):
		return "thinkingmachines"
	case hasModelTokenPrefix(leaf, "palmyra"):
		return "writer"
	case hasModelTokenPrefix(leaf, "ling"), hasModelTokenPrefix(leaf, "ring"), strings.Contains(leaf, "lingsante"):
		return "antgroup"
	case strings.Contains(leaf, "ernie"), strings.Contains(leaf, "wenxin"), strings.Contains(leaf, "qianfan"),
		strings.Contains(leaf, "paddleocr"), strings.Contains(leaf, "cobuddy"):
		return "wenxin"
	case strings.Contains(leaf, "sparkdesk"), strings.Contains(leaf, "xfyun"), strings.Contains(leaf, "iflytek"),
		hasModelTokenPrefix(leaf, "spark"):
		return "spark"
	case strings.Contains(leaf, "baichuan"):
		return "baichuan"
	case hasModelTokenPrefix(leaf, "yi"):
		return "yi"
	case strings.Contains(leaf, "internlm"), strings.Contains(leaf, "internvl"):
		return "internlm"
	case strings.Contains(leaf, "sensenova"), strings.Contains(leaf, "sensechat"):
		return "sensenova"
	case strings.Contains(leaf, "skywork"):
		return "skywork"
	case strings.Contains(leaf, "tiangong"):
		return "tiangong"
	case strings.Contains(leaf, "kwaipilot"), strings.Contains(leaf, "kwaikat"), hasModelTokenPrefix(leaf, "kat"):
		return "kwaipilot"
	case strings.Contains(leaf, "kling"):
		return "kling"
	case strings.Contains(leaf, "vidu"):
		return "vidu"
	case strings.Contains(leaf, "pangu"):
		return "huawei"
	case hasModelTokenPrefix(leaf, "bge"):
		return "baai"
	case hasModelTokenPrefix(leaf, "laguna"), strings.Contains(leaf, "poolside"):
		return "poolside"
	case hasModelTokenPrefix(leaf, "kolibri"), hasModelTokenPrefix(leaf, "pharia"), hasModelTokenPrefix(leaf, "luminous"),
		strings.Contains(leaf, "aleph-alpha"):
		return "alephalpha"
	case hasModelTokenPrefix(leaf, "schematron"):
		return "inference"
	case hasModelTokenPrefix(leaf, "morph"):
		return "morph"
	case hasModelTokenPrefix(leaf, "relace"):
		return "relace"
	case hasModelTokenPrefix(leaf, "venice"):
		return "venice"
	case hasModelTokenPrefix(leaf, "rwkv"):
		return "rwkv"
	case hasModelTokenPrefix(leaf, "openelm"):
		return "apple"
	case strings.Contains(leaf, "hyperclova"), hasModelTokenPrefix(leaf, "clova"):
		return "naver"
	case hasModelTokenPrefix(leaf, "aya"), strings.Contains(leaf, "-aya"):
		return "aya"
	case strings.Contains(leaf, "command-"), strings.Contains(leaf, "command_"), leaf == "command",
		hasModelTokenPrefix(leaf, "north"), strings.HasPrefix(leaf, "cohere-"):
		return "cohere"
	case hasModelTokenPrefix(leaf, "nova"), strings.Contains(leaf, "amazon.nova"), strings.Contains(leaf, "amazon-nova"):
		return "nova"
	case hasModelTokenPrefix(leaf, "ergo"), hasModelTokenPrefix(leaf, "titan"),
		strings.HasPrefix(leaf, "amazon-"), strings.HasPrefix(leaf, "amazon."):
		return "aws"
	case hasModelTokenPrefix(leaf, "phi"), hasModelTokenPrefix(leaf, "mai"), strings.Contains(leaf, "wizardlm"),
		hasModelTokenPrefix(leaf, "e5"), strings.Contains(leaf, "-e5-"),
		strings.Contains(leaf, "mini-lm"), strings.Contains(leaf, "mini_lm"), strings.Contains(leaf, "minilm"):
		return "microsoft"
	case strings.Contains(leaf, "granite"), hasModelTokenPrefix(leaf, "allam"):
		return "ibm"
	case strings.Contains(leaf, "arcee"), hasModelTokenPrefix(leaf, "trinity"), strings.Contains(leaf, "virtuoso"):
		return "arcee"
	case strings.Contains(leaf, "jamba"), strings.Contains(leaf, "jurassic"):
		return "ai21"
	case strings.Contains(leaf, "mercury"):
		return "inception"
	case hasModelTokenPrefix(leaf, "lfm"), strings.Contains(leaf, "liquid"):
		return "liquid"
	case hasModelTokenPrefix(leaf, "solar"):
		return "upstage"
	case strings.Contains(leaf, "exaone"):
		return "lg"
	case strings.Contains(leaf, "falcon"):
		return "tii"
	case strings.Contains(leaf, "dbrx"):
		return "dbrx"
	case strings.Contains(leaf, "arctic"):
		return "snowflake"
	case strings.Contains(leaf, "inflection"):
		return "inflection"
	case hasModelTokenPrefix(leaf, "ultramarine"):
		return "fireworks"
	case hasModelTokenPrefix(leaf, "flux"):
		return "flux"
	case hasModelTokenPrefix(leaf, "recraft"):
		return "recraft"
	case hasModelTokenPrefix(leaf, "ideogram"):
		return "ideogram"
	case hasModelTokenPrefix(leaf, "runway"):
		return "runway"
	case hasModelTokenPrefix(leaf, "luma"), hasModelTokenPrefix(leaf, "ray2"), hasModelTokenPrefix(leaf, "ray-2"):
		return "luma"
	case hasModelTokenPrefix(leaf, "pika"):
		return "pika"
	case strings.Contains(leaf, "midjourney"):
		return "midjourney"
	case strings.Contains(leaf, "stable-diffusion"), strings.Contains(leaf, "sdxl"), hasModelTokenPrefix(leaf, "sd3"),
		strings.HasPrefix(leaf, "stable-image"), strings.HasPrefix(leaf, "stable-video"):
		return "stability"
	case hasModelTokenPrefix(leaf, "suno"):
		return "suno"
	case hasModelTokenPrefix(leaf, "udio"):
		return "udio"
	case strings.Contains(leaf, "elevenlabs"):
		return "elevenlabs"
	case strings.Contains(leaf, "fish-speech"), strings.Contains(leaf, "fishaudio"):
		return "fishaudio"
	case strings.Contains(leaf, "topazlabs"):
		return "topazlabs"
	case strings.Contains(leaf, "voyage"):
		return "voyage"
	case strings.Contains(leaf, "jina"):
		return "jina"
	}

	// Pass 2a: Fall back to explicitly recognized org/provider path segments
	// from innermost outward (ignoring generic segments like "custom", "group", "pro").
	for i := len(provs) - 1; i >= 0; i-- {
		if slug := knownProviderBrandSlug(provs[i]); slug != "" && hasBrandLogo(slug) {
			return slug
		}
	}

	// Pass 2b: Future-proof direct match against embedded ai-logo library for
	// any newly encountered org path segment (e.g. "coze/...", "dify/...").
	for i := len(provs) - 1; i >= 0; i-- {
		if slug := autoAILogoOrgSlug(provs[i]); slug != "" {
			return slug
		}
	}

	// Pass 3: Fall back to the active runtime's brand logo.
	return aiBrandSlug(runtimeID)
}

func aiBrandSVG(id string, color bool) *ui.SVG {
	svg, _ := brandSVG(aiBrandSlug(id), color)
	if svg == nil {
		return kubai.Sparkles()
	}
	return svg
}

func brandSVG(slug string, preferColor bool) (svg *ui.SVG, colored bool) {
	switch slug {
	case "pi":
		return piBrandIcon, false
	case "dim":
		return dimBrandIcon, false
	case "magpie":
		return magpieBrandIcon, false
	case "opencode":
		if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
			return svg, false
		}
		return opencodeBrandIcon, false
	case "reflection":
		if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
			return svg, false
		}
		return reflectionBrandIcon, false
	case "thinkingmachines":
		if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
			return svg, false
		}
		return thinkingMachinesBrandIcon, false
	case "writer":
		if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
			return svg, false
		}
		return writerBrandIcon, false
	case "subq":
		if preferColor {
			if svg, err := ailogo.Parse(slug, ailogo.Color); err == nil {
				return svg, true
			}
			return subqBrandColorIcon, true
		}
		if svg, err := ailogo.Parse(slug, ailogo.Mono); err == nil {
			return svg, false
		}
		return subqBrandMonoIcon, false
	}
	if preferColor && slug != "openai" && slug != "kimi" && slug != "voyage" {
		if svg, err := ailogo.Parse(slug, ailogo.Color); err == nil {
			return svg, true
		}
	}
	svg, _ = ailogo.Parse(slug, ailogo.Mono)
	return svg, false
}

func brandMark(slug string, size float32) ui.Element {
	return runtimeLogoTinted(slug, size, s.Palette.TextMuted)
}

func runtimeLogo(runtimeID string, size float32) ui.Element {
	return brandMark(aiBrandSlug(runtimeID), size)
}

func runtimeLogoTinted[C s.ColorValue](runtimeID string, size float32, monoCol C) ui.Element {
	svg, colored := brandSVG(aiBrandSlug(runtimeID), true)
	if colored {
		return ui.Image(svg).Fit(ui.Contain).Style(s.Width(size), s.Height(size), s.TextColor(monoCol), s.NoShrink(true))
	}
	if svg == nil {
		svg = kubai.Sparkles()
	}
	return ui.Icon(svg).Style(s.Width(size), s.Height(size), s.FontSize(size), s.TextColor(monoCol), s.NoShrink(true))
}

func modelLogo(runtimeID, model string, size float32) ui.Element {
	return brandMark(modelBrandSlug(runtimeID, model), size)
}

func runtimeLogoMono[C s.ColorValue](runtimeID string, size float32, color C) ui.Element {
	svg := aiBrandSVG(runtimeID, false)
	return ui.Icon(svg).Style(s.Width(size), s.Height(size), s.TextColor(color), s.NoShrink(true))
}

type btnOpts struct {
	Variant    action.ButtonVariant
	Size       ltheme.Size
	Icon       *ui.SVG
	IconFn     func() *ui.SVG
	EndIcon    *ui.SVG
	Disabled   bool
	DisabledFn func() bool
	Loading    bool
	LoadingFn  func() bool
	Danger     bool
	Tooltip    string
	TooltipFn  func() string
	Hotkey     string
}

var uiButtonTransition = &ui.Transition{
	Animation: ui.Animation{
		Duration: 150 * time.Millisecond,
		Ease:     ui.CubicBezier(0.32, 0.72, 0, 1),
	},
	Colors: true,
}

func lobeBtn[P paletteValue, S ui.StringValue](pal P, key string, label S, o btnOpts) ui.Element {
	c := ui.Current()
	isLoading := func() bool {
		return o.Loading || (o.LoadingFn != nil && o.LoadingFn())
	}
	isDisabled := func() bool {
		return o.Disabled || isLoading() || (o.DisabledFn != nil && o.DisabledFn())
	}
	var b ui.Element
	if o.DisabledFn != nil || o.LoadingFn != nil {
		b = ui.ButtonBase().Key(key).Label(label).Disabled(isDisabled)
	} else {
		b = ui.ButtonBase().Key(key).Label(label).Disabled(o.Disabled || o.Loading)
	}
	b = action.StyleButton(b, "", action.ButtonProps{Variant: o.Variant, Size: o.Size}).Style(
		s.Radius(radiusControl),
		s.Disabled(s.Opacity(0.45), s.Cursor(s.CursorNotAllowed)),
		s.Dynamic(func() s.Attr {
			p := readPalette(pal)
			reduceMotion := p.ReduceMotion || c.Preferences().ReduceMotion
			attrs := make([]s.Attr, 0, 8)
			if o.Danger {
				attrs = append(attrs,
					s.Background(p.DangerSurface),
					s.BorderWidth(1),
					s.BorderColor(p.Danger.Alpha(0.28)),
					s.TextColor(p.Danger),
					s.Hover(s.Background(p.DangerSurface.Mix(p.Danger, 0.12))),
					s.Pressed(s.Background(p.DangerSurface.Mix(p.Danger, 0.22))),
				)
			}
			if !reduceMotion && !p.InstantTransition {
				if p.Transition != nil {
					attrs = append(attrs, ui.Animate(p.Transition))
				}
				if str, ok := any(label).(string); ok && str == "" {
					attrs = append(attrs, s.Pressed(s.Scale(0.965)))
				}
			}
			return s.Of(attrs...)
		}),
	)
	iconSize := float32(14)
	if o.Size == ltheme.Small {
		iconSize = 13
	} else if o.Size == ltheme.Large {
		iconSize = 16
	}
	renderSpinner := func() {
		spinFg := func() s.Color {
			p := readPalette(pal)
			if o.Danger {
				return p.Danger
			}
			if o.Variant == action.Primary {
				return p.PrimaryFg
			}
			return p.Text
		}
		p0 := ui.Untrack(func() palette { return readPalette(pal) })
		rm0 := p0.ReduceMotion || c.Preferences().ReduceMotion
		paintSpinningIcon(key+"-spin", kubai.LoaderCircle(), iconSize, iconSize, spinFg, time.Second, rm0)
	}
	renderIcon := func() {
		if o.IconFn != nil {
			ui.Icon(o.IconFn).Style(s.FontSize(iconSize), s.NoShrink(true))
		} else if o.Icon != nil {
			ui.Icon(o.Icon).Style(s.FontSize(iconSize), s.NoShrink(true))
		}
	}
	b.Children(func() {
		if o.LoadingFn != nil {
			ui.Show(isLoading, renderSpinner, renderIcon)
		} else if o.Loading {
			renderSpinner()
		} else {
			renderIcon()
		}
		if str, ok := any(label).(string); ok {
			if str != "" {
				ui.Text(str).Style(s.SingleLine(true))
			}
		} else {
			ui.Show(func() bool { return readString(label) != "" }, func() {
				ui.Text(label).Style(s.SingleLine(true))
			})
		}
		if o.EndIcon != nil {
			ui.Icon(o.EndIcon).Style(s.FontSize(iconSize), s.NoShrink(true))
		}
	})
	if o.TooltipFn != nil {
		overlay.Tooltip(b, o.TooltipFn, overlay.TooltipProps{Hotkey: o.Hotkey})
	} else if o.Tooltip != "" {
		overlay.Tooltip(b, o.Tooltip, overlay.TooltipProps{Hotkey: o.Hotkey})
	}
	return b
}

func iconActionBtn[P paletteValue, S ui.StringValue, I ui.SVGValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal P, key string, title S, hk string, icon I, active B1, disabled B2, blockSize, glyphSize float32,
) ui.Element {
	b := ui.ButtonBase().Key(key).Label(title).Disabled(disabled).Style(
		s.Width(blockSize), s.Height(blockSize), s.Radius(6),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.BorderWidth(1), s.Cursor(s.CursorPointer),
		s.Disabled(s.Opacity(0.42), s.Cursor(s.CursorNotAllowed)),
		s.Dynamic(func() s.Attr {
			p := readPalette(pal)
			if readBool(active) {
				return s.Of(
					s.Background(p.SurfaceHover),
					s.BorderColor(p.Border),
					s.TextColor(p.Text),
					s.Hover(s.Background(p.SurfaceHover), s.BorderColor(p.BorderStrong), s.TextColor(p.Text)),
					p.TransitionAttr,
				)
			}
			return s.Of(
				s.Background(s.Transparent),
				s.BorderColor(s.Transparent),
				s.TextColor(p.IconMuted),
				s.Hover(s.Background(p.SurfaceHover), s.BorderColor(s.Transparent), s.TextColor(p.Text)),
				s.Pressed(s.Background(p.SurfacePressed), s.BorderColor(s.Transparent), s.TextColor(p.Text)),
				p.TransitionAttr,
			)
		}),
	)
	b.Children(func() {
		ui.Icon(icon).Style(s.FontSize(glyphSize))
	})
	if str, ok := any(title).(string); !ok || str != "" {
		overlay.Tooltip(b, title, overlay.TooltipProps{Hotkey: hk})
	}
	return b
}

func toolbarIconBtn[P paletteValue, S ui.StringValue, I ui.SVGValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal P, key string, title S, hk string, icon I, active B1, disabled B2,
) ui.Element {
	return iconActionBtn(pal, key, title, hk, icon, active, disabled, 28, 15)
}

func sidebarIconBtn[P paletteValue, S ui.StringValue, I ui.SVGValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal P, key string, title S, hk string, icon I, active B1, disabled B2,
) ui.Element {
	return iconActionBtn(pal, key, title, hk, icon, active, disabled, 26, 14.5)
}

func toolbarPill[P paletteValue, S1 ui.StringValue, S2 ui.StringValue, S3 ui.StringValue, B ui.BoolValue](
	pal P, key string, label S1, tip S2, hk string, icon *ui.SVG, badge S3, active B,
) ui.Element {
	b := ui.ButtonBase().Key(key).Label(label).Style(
		s.Height(28), s.Padding(0, 9), s.Gap(6), s.Radius(7),
		s.Align(s.Center), s.NoShrink(true), s.Cursor(s.CursorPointer),
		s.BorderWidth(1),
		s.Dynamic(func() s.Attr {
			p := readPalette(pal)
			if readBool(active) {
				return s.Of(
					s.Background(p.SurfaceHover), s.BorderColor(p.Border), s.TextColor(p.Text),
					p.TransitionAttr,
				)
			}
			return s.Of(
				s.Background(s.Transparent), s.BorderColor(s.Transparent), s.TextColor(p.TextMuted),
				s.Hover(s.Background(p.Surface), s.TextColor(p.Text)),
				p.TransitionAttr,
			)
		}),
	)
	b.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(s.FontSize(14), s.NoShrink(true))
		}
		if str, ok := any(label).(string); ok {
			if str != "" {
				ui.Text(str).Style(s.FontSize(12), s.FontWeight(540), s.SingleLine(true))
			}
		} else {
			ui.Show(func() bool { return readString(label) != "" }, func() {
				ui.Text(label).Style(s.FontSize(12), s.FontWeight(540), s.SingleLine(true))
			})
		}
		if str, ok := any(badge).(string); ok {
			if str != "" {
				ui.Text(str).Style(
					s.FontSize(10), s.FontWeight(620), s.FontFeatures("tnum"),
					s.TextColor(func() s.Color { return readPalette(pal).Accent }),
					s.Padding(1, 5), s.Radius(999),
					s.Background(func() s.Color { return readPalette(pal).AccentSurface }),
					s.SingleLine(true),
				)
			}
		} else {
			ui.Show(func() bool { return readString(badge) != "" }, func() {
				ui.Text(badge).Style(
					s.FontSize(10), s.FontWeight(620), s.FontFeatures("tnum"),
					s.TextColor(func() s.Color { return readPalette(pal).Accent }),
					s.Padding(1, 5), s.Radius(999),
					s.Background(func() s.Color { return readPalette(pal).AccentSurface }),
					s.SingleLine(true),
				)
			})
		}
	})
	if str, ok := any(tip).(string); !ok || str != "" {
		overlay.Tooltip(b, tip, overlay.TooltipProps{Hotkey: hk})
	}
	return b
}

type projectSymbolSpec struct {
	Key  string
	Icon func() *ui.SVG
}

var projectSymbols = []projectSymbolSpec{
	{Key: "folder", Icon: kubai.Folder},
	{Key: "code", Icon: kubai.Code},
	{Key: "terminal", Icon: kubai.Terminal},
	{Key: "rocket", Icon: kubai.Rocket},
	{Key: "globe", Icon: kubai.Globe},
	{Key: "layers", Icon: kubai.Layers},
	{Key: "cpu", Icon: kubai.Cpu},
	{Key: "sparkles", Icon: kubai.Sparkles},
	{Key: "database", Icon: kubai.Database},
	{Key: "box", Icon: kubai.Box},
	{Key: "wrench", Icon: kubai.Wrench},
	{Key: "flame", Icon: kubai.Flame},
}

func projectSymbolSVG(key string) *ui.SVG {
	k := strings.ToLower(strings.TrimSpace(key))
	for _, spec := range projectSymbols {
		if spec.Key == k {
			return spec.Icon()
		}
	}
	return kubai.Folder()
}

func projectBadge[B ui.BoolValue](proj domain.Project, dark B, size float32) ui.Element {
	colorKey := ""
	if proj.Icon != nil {
		colorKey = proj.Icon.Color
	}
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.BorderWidth(1),
		s.Dynamic(func() s.Attr {
			bg, fg, border := projectSwatchColors(colorKey, proj.Name, readBool(dark))
			return s.Of(s.Background(bg), s.BorderColor(border), s.TextColor(fg))
		}),
	).Children(func() {
		if proj.Icon != nil && proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
			iconSz := size * 0.58
			if iconSz < 10 {
				iconSz = 10
			}
			ui.Icon(projectSymbolSVG(proj.Icon.Name)).Style(s.FontSize(iconSz))
			return
		}
		text := monogramLetters(proj.Name)
		if proj.Icon != nil && strings.TrimSpace(proj.Icon.Text) != "" {
			text = strings.ToUpper(strings.TrimSpace(proj.Icon.Text))
		}
		fontSize := size * 0.48
		if fontSize < 8.5 {
			fontSize = 8.5
		}
		ui.Text(text).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func projectBadgeMuted[P paletteValue](proj domain.Project, pal P, size float32) ui.Element {
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.Background(func() s.Color { return readPalette(pal).SidebarControl }),
		s.TextColor(func() s.Color { return readPalette(pal).TextSubtle }),
	).Children(func() {
		if proj.Icon != nil && proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
			iconSz := size * 0.56
			if iconSz < 10 {
				iconSz = 10
			}
			ui.Icon(projectSymbolSVG(proj.Icon.Name)).Style(s.FontSize(iconSz))
			return
		}
		text := monogramLetters(proj.Name)
		if proj.Icon != nil && strings.TrimSpace(proj.Icon.Text) != "" {
			text = strings.ToUpper(strings.TrimSpace(proj.Icon.Text))
		}
		fontSize := size * 0.46
		if fontSize < 8.5 {
			fontSize = 8.5
		}
		ui.Text(text).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func projectMonogram[B ui.BoolValue](name string, dark B, size float32) ui.Element {
	fontSize := size * 0.48
	if fontSize < 9 {
		fontSize = 9
	}
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.BorderWidth(1),
		s.Dynamic(func() s.Attr {
			bg, fg, border := monogramStyle(name, readBool(dark))
			return s.Of(s.Background(bg), s.BorderColor(border), s.TextColor(fg))
		}),
	).Children(func() {
		ui.Text(monogramLetters(name)).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func projectMonogramMuted[P paletteValue](name string, pal P, size float32) ui.Element {
	fontSize := size * 0.46
	if fontSize < 9 {
		fontSize = 9
	}
	radius := size * 0.28
	return ui.Box().Style(
		s.Width(size), s.Height(size), s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.Background(func() s.Color { return readPalette(pal).SidebarControl }),
		s.TextColor(func() s.Color { return readPalette(pal).TextSubtle }),
	).Children(func() {
		ui.Text(monogramLetters(name)).Style(s.FontSize(fontSize), s.FontWeight(700), s.SingleLine(true))
	})
}

func statusPill[S ui.StringValue, C1 s.ColorValue, C2 s.ColorValue](text S, fg C1, bg C2, spinning bool) ui.Element {
	reduceMotion := ui.Current().Preferences().ReduceMotion
	return ui.Row().Style(
		s.Align(s.Center), s.Gap(5), s.Padding(2, 8), s.Radius(999), s.NoShrink(true),
		s.Background(bg), s.BorderWidth(1),
		s.BorderColor(func() s.Color { return readColor(fg).Alpha(0.22) }),
	).Children(func() {
		if spinning {
			paintSpinningIcon("", kubai.LoaderCircle(), 11, 11, fg, time.Second, reduceMotion)
		} else {
			ui.Box().Style(s.Width(6), s.Height(6), s.Radius(3), s.Background(fg), s.NoShrink(true))
		}
		ui.Text(text).Style(s.FontSize(11), s.FontWeight(560), s.TextColor(fg), s.SingleLine(true))
	})
}

func fieldLabel[P paletteValue, S ui.StringValue](pal P, text S) ui.Element {
	return ui.Text(text).Style(
		s.FontSize(12), s.FontWeight(560),
		s.TextColor(func() s.Color { return readPalette(pal).TextMuted }),
	)
}
