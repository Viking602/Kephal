package ui

import (
	"encoding/json"
	"image"
	"os"
	"sort"
	"strings"
	"testing"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestModelBrandSlugCoverage(t *testing.T) {
	cases := []struct {
		runtime string
		model   string
		want    string
	}{
		// OpenCode Go / multi-vendor catalog models
		{"codex", "opencode-go/hy3", "hunyuan"},
		{"codex", "opencode-go/hy4", "hunyuan"},
		{"codex", "opencode-go/hy4-flash", "hunyuan"},
		{"codex", "opencode-go/hy4-preview", "hunyuan"},
		{"codex", "opencode-go/hy-mt3-pro", "hunyuan"},
		{"codex", "opencode-go/longcat-2.5", "longcat"},
		{"codex", "opencode-go/mimo-v2.6-flash", "xiaomi"},
		{"codex", "opencode-go/mimo-v2.6-pro", "xiaomi"},
		{"codex", "opencode-go/beam-contributor", "reflection"},
		{"codex", "reflection/Beam-1.0-501B-A23B", "reflection"},
		{"codex", "opencode-go/muse-spark-1.2-contributor", "meta"},
		{"codex", "opencode-go/muse-spark-1.3-contributor", "meta"},
		{"codex", "meta/muse-ember-1.0", "meta"},
		{"codex", "meta/muse-wonder-1.0", "meta"},
		{"codex", "meta-models/Muse-Glimmer-30B", "meta"},
		{"codex", "opencode-go/step-5", "stepfun"},
		{"codex", "stepfun/step-3.5-flash", "stepfun"},
		{"codex", "stepfun/stepaudio-2.5-chat", "stepfun"},
		{"codex", "opencode-go/subq-savant-1.4-free", "subq"},
		{"codex", "subq/subq-savant-1.4", "subq"},
		{"codex", "opencode-go/iceman-contributor-free", "opencode"},
		{"codex", "opencode-go/kimi-k3", "kimi"},
		{"codex", "opencode-go/kimi-k3.1-pro", "kimi"},
		{"codex", "opencode-go/grok-4.7", "grok"},
		{"codex", "opencode-go/glm-5.4", "zhipu"},
		{"codex", "opencode-go/minimax-m4", "minimax"},
		{"codex", "opencode-go/deepseek-v4.1-flash", "deepseek"},
		{"codex", "opencode-go/qwen4-max", "qwen"},

		// Broad multi-vendor model families (OpenCode / OpenRouter / SiliconFlow / Bedrock / Vertex / Vercel / Poe)
		{"pi", "digitalocean/openai-gpt-image-1", "openai"},
		{"pi", "digitalocean/openai-o3", "openai"},
		{"pi", "digitalocean/openai-o3-mini", "openai"},
		{"pi", "regolo-ai/faster-whisper-large-v3", "openai"},
		{"pi", "poe/openai/sora-2", "sora"},
		{"pi", "poe/google/nano-banana-pro", "nanobanana"},
		{"pi", "google/lyria-3-pro-preview", "gemini"},
		{"pi", "google/deep-research-preview-04-2026", "gemini"},
		{"pi", "google/gemma-4-31b-it", "gemma"},
		{"pi", "trustedtokens/google/diffusiongemma-26B-A4B-it", "gemma"},
		{"pi", "opencode/amazon-ergo-1.0", "aws"},
		{"pi", "kimchi/ergo-1.0", "aws"},
		{"pi", "vercel/amazon/titan-embed-text-v2", "aws"},
		{"pi", "opencode/inkling-2-small-free", "thinkingmachines"},
		{"pi", "venice/inkling-2-mini", "thinkingmachines"},
		{"pi", "merge-gateway/writer/palmyra-x5", "writer"},
		{"pi", "venice/aion-labs-aion-3-5", "aionlabs"},
		{"pi", "openrouter/aion-labs/aion-rp-llama-3.1-8b", "aionlabs"},
		{"pi", "opencode/laguna-s-2.1-free", "poolside"},
		{"pi", "cortecs/kolibri-1", "alephalpha"},
		{"pi", "huawei-maas/openpangu-2.0-pro", "huawei"},
		{"pi", "stepping-stone/BAAI/bge-m3", "baai"},
		{"pi", "openrouter/inference-net/schematron-v2-small", "inference"},
		{"pi", "openrouter/morph/morph-v3-fast", "morph"},
		{"pi", "openrouter/relace/relace-apply-3", "relace"},
		{"pi", "venice/venice-uncensored-1-2", "venice"},
		{"pi", "openrouter/cognitivecomputations/dolphin-mistral-24b-venice-edition", "dolphin"},
		{"pi", "alibaba-token-plan/happyhorse-1.1-i2v", "happyhorse"},
		{"pi", "opencode/ling-3.1-flash-free", "antgroup"},
		{"pi", "opencode/ring-2.6-1t-free", "antgroup"},
		{"pi", "openrouter/inclusionai/lingsante-3.1-air-vl", "antgroup"},
		{"pi", "opencode/nemotron-3-super-free", "nvidia"},
		{"pi", "nvidia/llama-3.1-nemotron-70b-instruct", "nvidia"},
		{"pi", "opencode/trinity-large-preview-free", "arcee"},
		{"pi", "opencode/north-mini-code-free", "cohere"},
		{"pi", "siliconflow/Pro/z-ai/GLM-5.3-Flash", "zhipu"},
		{"pi", "siliconflow/Pro/deepseek-ai/DeepSeek-V3", "deepseek"},
		{"pi", "bedrock/anthropic.claude-3-5-sonnet-20241022-v2:0", "claude"},
		{"pi", "bedrock/amazon.nova-pro-v1:0", "nova"},
		{"pi", "amazon-bedrock/global.openai.gpt-5.6-sol", "openai"},
		{"pi", "amazon-bedrock/openai.gpt-oss-120b-1:0", "openai"},
		{"pi", "amazon-bedrock/us-gov.openai.gpt-oss-120b-1:0", "openai"},
		{"pi", "databricks/system.ai.gpt-6-2-sol", "openai"},
		{"pi", "edenai/~gpt-sol-latest", "openai"},
		{"pi", "amazon-bedrock/us.writer.palmyra-x5-v1:0", "writer"},
		{"pi", "amazon-bedrock/global.amazon.ergo-1.0", "aws"},
		{"pi", "azure-cognitive-services/text-embedding-3-large", "openai"},
		{"pi", "vercel/google/text-multilingual-embedding-002", "gemini"},
		{"pi", "gitlab/duo-chat-opus-4-6", "claude"},
		{"pi", "gitlab/duo-chat-sonnet-5", "claude"},
		{"pi", "gitlab/duo-chat-haiku-5-5", "claude"},
		{"pi", "boundless/dsv4", "deepseek"},
		{"pi", "tencent-tokenhub/kimi-k3", "kimi"},
		{"pi", "volcengine/deepseek-r1", "deepseek"},
		{"pi", "volcengine/doubao-seed-1-6", "doubao"},
		{"pi", "bytedance-seed/seed-2.0-mini", "doubao"},
		{"pi", "byteplus/dola-seed-2-1-turbo", "doubao"},
		{"pi", "vercel/bytedance/seedance-2.0-fast", "bytedance"},
		{"pi", "vercel/bytedance/seedream-4.5", "bytedance"},
		{"pi", "openrouter/bytedance/ui-tars-1.5-7b", "bytedance"},
		{"pi", "openrouter/x-ai/grok-4", "grok"},
		{"pi", "vercel/spacexai/grok-imagine-image", "grok"},
		{"pi", "openrouter/mistralai/codestral-2501", "mistral"},
		{"pi", "openrouter/mistralai/pixtral-large-2411", "mistral"},
		{"pi", "openrouter/baidu/ernie-4.5", "wenxin"},
		{"pi", "novita-ai/paddlepaddle/paddleocr-vl", "wenxin"},
		{"pi", "xfyun/spark-4.0-ultra", "spark"},
		{"pi", "baichuan/baichuan4-turbo", "baichuan"},
		{"pi", "01-ai/yi-lightning", "yi"},
		{"pi", "internlm/internlm3-8b-instruct", "internlm"},
		{"pi", "sensetime/sensenova-v6", "sensenova"},
		{"pi", "kunlun/skywork-o1", "skywork"},
		{"pi", "tiangong/tiangong-3", "tiangong"},
		{"pi", "kuaishou/kat-coder", "kwaipilot"},
		{"pi", "kling/kling-v2-6", "kling"},
		{"pi", "microsoft/phi-4-multimodal", "microsoft"},
		{"pi", "github-copilot/mai-code-2-flash", "microsoft"},
		{"pi", "digitalocean/e5-large-v2", "microsoft"},
		{"pi", "ibm-granite/granite-4.2-8b", "ibm"},
		{"pi", "groq/allam-2-7b", "ibm"},
		{"pi", "perplexity/sonar-pro", "perplexity"},
		{"pi", "perplexity/llama-3.1-sonar-large", "perplexity"},
		{"pi", "vercel/perplexity/pplx-embed-v1-4b", "perplexity"},
		{"pi", "allenai/olmo-2-32b", "ai2"},
		{"pi", "allenai/llama-3.1-tulu-3-70b", "ai2"},
		{"pi", "ai21/jamba-1.6-large", "ai21"},
		{"pi", "inception/mercury-coder-small", "inception"},
		{"pi", "liquid/lfm-2-24b", "liquid"},
		{"pi", "upstage/solar-pro4", "upstage"},
		{"pi", "lgai/exaone-3.5-32b", "lg"},
		{"pi", "naver/hyperclova-x", "naver"},
		{"pi", "tiiuae/falcon-3-10b", "tii"},
		{"pi", "nousresearch/hermes-3-llama-3.1-405b", "nousresearch"},
		{"pi", "databricks/dbrx-instruct", "dbrx"},
		{"pi", "snowflake/snowflake-arctic-instruct", "snowflake"},
		{"pi", "cohere/aya-expanse-32b", "aya"},
		{"pi", "fireworks-ai/accounts/fireworks/models/ultramarine-1-flash-us", "fireworks"},
		{"pi", "digitalocean/fal-ai/flux/schnell", "flux"},
		{"pi", "vercel/recraft/recraft-v4-pro", "recraft"},
		{"pi", "poe/ideogramai/ideogram-v2", "ideogram"},
		{"pi", "poe/runwayml/runway-gen-4-turbo", "runway"},
		{"pi", "poe/lumalabs/ray2", "luma"},
		{"pi", "digitalocean/stable-diffusion-3.5-large", "stability"},
		{"pi", "digitalocean/fal-ai/fast-sdxl", "stability"},
		{"pi", "poe/elevenlabs/elevenlabs-v3", "elevenlabs"},
		{"pi", "vercel/fish-audio/s2.1-pro", "fishaudio"},
		{"pi", "poe/topazlabs-co/topazlabs", "topazlabs"},
		{"pi", "rwkv/rwkv-7-world", "rwkv"},
		{"pi", "apple/openelm-3b", "apple"},
		{"pi", "openrouter/auto", "openrouter"},

		// Future-proof auto ai-logo org match (not hardcoded in Pass 1)
		{"pi", "coze/custom-workflow-v1", "coze"},
		{"pi", "dify/custom-agent-v1", "dify"},

		// Collision / negative guards
		{"agy", "gemini-4-hydrogen", "gemini"},
		{"agy", "gemini-pro-orchestrator-neon", "antigravity"},
		{"codex", "gpt-5.3-codex-spark", "openai"},
		{"pi", "custom/my-local-model", "pi"},
		{"pi", "go/my-model", "pi"},
		{"pi", "max/my-model", "pi"},
		{"pi", "neon/my-model", "pi"},
		{"pi", "pulse/my-model", "pi"},
		{"pi", "arc/my-model", "pi"},
		{"pi", "medium/my-model", "pi"},
		{"pi", "swift/my-model", "pi"},
		{"pi", "stepping-stone/custom-model", "pi"},
		{"pi", "magpie/group/daily-coding", "magpie"},
	}

	for _, tc := range cases {
		got := modelBrandSlug(tc.runtime, tc.model)
		if got != tc.want {
			t.Errorf("modelBrandSlug(%q, %q) = %q, want %q", tc.runtime, tc.model, got, tc.want)
		}
		if !hasBrandLogo(got) {
			t.Errorf("modelBrandSlug(%q, %q) -> %q has no brand logo", tc.runtime, tc.model, got)
		}
	}
}

func TestAllMappedBrandLogosRenderVisibly(t *testing.T) {
	slugs := []string{
		// Priority models from OpenCode Go & core runtimes
		"hunyuan", "longcat", "xiaomi", "stepfun", "meta",
		"reflection", "subq", "thinkingmachines", "writer", "opencode",
		"doubao", "volcengine", "bytedance", "tencent", "openai",
		"claude", "gemini", "gemma", "nanobanana", "sora",
		"antigravity", "deepseek", "qwen", "grok", "mistral",
		"kimi", "minimax", "zhipu", "antgroup", "nvidia",
		// Extended AI model & media families
		"microsoft", "ibm", "nova", "aws", "cohere",
		"aya", "perplexity", "arcee", "ai2", "ai21",
		"inception", "liquid", "upstage", "lg", "naver",
		"tii", "nousresearch", "dbrx", "snowflake", "inflection",
		"wenxin", "spark", "baichuan", "yi", "internlm",
		"sensenova", "skywork", "tiangong", "kwaipilot", "kling",
		"hailuo", "vidu", "jimeng", "aionlabs", "poolside",
		"alephalpha", "huawei", "baai", "inference", "morph",
		"relace", "venice", "dolphin", "happyhorse", "rwkv",
		"apple", "flux", "bfl", "recraft", "ideogram",
		"runway", "luma", "pika", "midjourney", "stability",
		"suno", "udio", "elevenlabs", "fishaudio", "assemblyai",
		"topazlabs", "voyage", "jina", "openrouter", "siliconcloud",
		"ollama", "lmstudio", "vllm", "newapi", "pi",
		"dim", "magpie",
	}

	for _, slug := range slugs {
		if svg, _ := brandSVG(slug, true); svg == nil {
			t.Fatalf("brandSVG(%q, true) returned nil", slug)
		}
		if svg, _ := brandSVG(slug, false); svg == nil {
			t.Fatalf("brandSVG(%q, false) returned nil", slug)
		}
	}

	const (
		cols = 12
		cell = 34
		icon = 20
	)
	rows := (len(slugs) + cols - 1) / cols
	w := float32(cols * cell)
	h := float32(rows * cell)

	bgSig := ui.NewSignal(s.Hex("#F7F5F0"))
	cfg := themeConfigFor("spring-missive")
	tt := ui.NewTester(func() {
		ui.Current().SetThemes(cfg.Theme(false), cfg.Theme(true))
		ui.Column().Style(s.Width(s.Fill), s.Height(s.Fill), s.Background(bgSig)).Children(func() {
			for r := 0; r < rows; r++ {
				ui.Row().Style(s.Height(cell)).Children(func() {
					for c := 0; c < cols; c++ {
						idx := r*cols + c
						ui.Box().Style(s.Width(cell), s.Height(cell), s.Align(s.Center), s.Justify(s.Center)).Children(func() {
							if idx < len(slugs) {
								brandMark(slugs[idx], icon)
							}
						})
					}
				})
			}
		})
	}, w, h)

	absDiff := func(a, b uint8) int {
		if a >= b {
			return int(a - b)
		}
		return int(b - a)
	}
	checkMode := func(mode string) {
		img := tt.Image()
		bg := bgSig.Peek()
		for i, slug := range slugs {
			r, c := i/cols, i%cols
			rect := image.Rect(c*cell, r*cell, (c+1)*cell, (r+1)*cell)
			visible := 0
			for y := rect.Min.Y; y < rect.Max.Y; y++ {
				for x := rect.Min.X; x < rect.Max.X; x++ {
					px := img.RGBAAt(x, y)
					ink := s.RGB(px.R, px.G, px.B)
					maxDelta := max(absDiff(px.R, bg.R), max(absDiff(px.G, bg.G), absDiff(px.B, bg.B)))
					if contrastRatio(ink, bg) >= 1.35 || maxDelta >= 60 {
						visible++
					}
				}
			}
			if visible < 16 {
				t.Errorf("%s mode: brand logo %q rendered only %d visible pixels", mode, slug, visible)
			}
		}
		saveShotIfRequested(t, "brand-logos-"+mode, img)
	}

	checkMode("light")
	bgSig.Set(s.Hex("#1E2028"))
	tt.SetDark(true)
	checkMode("dark")
}

// TestModelsDevCatalogCoverage audits modelBrandSlug against a local models.dev
// api.json snapshot when KEPHAL_MODELS_DEV_AUDIT is set.
func TestModelsDevCatalogCoverage(t *testing.T) {
	path := strings.TrimSpace(os.Getenv("KEPHAL_MODELS_DEV_AUDIT"))
	if path == "" {
		t.Skip("set KEPHAL_MODELS_DEV_AUDIT=<path-to-models-dev-api.json> to run catalog audit")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read audit catalog: %v", err)
	}
	var catalog map[string]struct {
		Models map[string]struct {
			Name   string `json:"name"`
			Family string `json:"family"`
		} `json:"models"`
	}
	if err := json.Unmarshal(raw, &catalog); err != nil {
		t.Fatalf("parse audit catalog: %v", err)
	}

	total, matchedBare, matchedWithProv := 0, 0, 0
	unmatchedByFam := map[string][]string{}
	for pk, pv := range catalog {
		for mid, m := range pv.Models {
			total++
			slugBare := modelBrandSlug("", mid)
			if slugBare != "" && hasBrandLogo(slugBare) {
				matchedBare++
			}
			slugProv := modelBrandSlug("", pk+"/"+mid)
			if slugProv != "" && hasBrandLogo(slugProv) {
				matchedWithProv++
			}
			if slugBare == "" || !hasBrandLogo(slugBare) {
				fam := strings.ToLower(strings.TrimSpace(m.Family))
				if fam == "" {
					fam = "(none)"
				}
				unmatchedByFam[fam] = append(unmatchedByFam[fam], pk+"/"+mid)
			}
		}
	}
	t.Logf("Total models: %d | matched bare mid: %d (%.2f%%) | matched prov/mid: %d (%.2f%%)",
		total, matchedBare, float64(matchedBare)*100/float64(total), matchedWithProv, float64(matchedWithProv)*100/float64(total))

	type row struct {
		fam string
		ids []string
	}
	var rows []row
	for fam, ids := range unmatchedByFam {
		sort.Strings(ids)
		rows = append(rows, row{fam: fam, ids: ids})
	}
	sort.Slice(rows, func(i, j int) bool { return len(rows[i].ids) > len(rows[j].ids) })
	t.Logf("Unmatched families (bare mid): %d", len(rows))
	for i, r := range rows {
		if i >= 45 {
			break
		}
		ex := r.ids[0]
		if len(r.ids) > 1 {
			ex += ", " + r.ids[1]
		}
		t.Logf("  %3d | %-28s | %s", len(r.ids), r.fam, ex)
	}
}
