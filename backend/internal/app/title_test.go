package app

import (
	"context"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

type fakeTitleAdapter struct {
	mu      sync.Mutex
	specs   []agent.Spec
	reply   string
	models  []domain.ModelInfo
	outcome agent.Outcome
}

func (f *fakeTitleAdapter) Probe(context.Context) agent.Info {
	return agent.Info{Available: true, Models: f.models}
}

func (f *fakeTitleAdapter) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	f.mu.Lock()
	f.specs = append(f.specs, spec)
	reply := f.reply
	out := f.outcome
	f.mu.Unlock()
	if reply != "" {
		_ = sink.Update(agent.Update{ID: "title-msg", Kind: "assistant", Text: reply, Status: "completed"})
	}
	if out.State == "" {
		out = agent.Result(domain.Completed, "ok")
	}
	return out
}

func TestSanitizeGeneratedTitle(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{`"优化侧边栏项目名展示。"`, "优化侧边栏项目名展示"},
		{"## 标题：排查线上支付回调延迟！\n第二行解释说明", "排查线上支付回调延迟"},
		{"**Fix Codex file citation parser**", "Fix Codex file citation parser"},
		{"```text\n「配额刷新与 AGY 优先级」\n```", "配额刷新与 AGY 优先级"},
		{"Title:   Implement session switch animation.  ", "Implement session switch animation"},
		{"   \n   ", ""},
		{"这是一个非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长的标题文本", "这是一个非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常长非常…"},
	}
	for _, tc := range cases {
		if got := sanitizeGeneratedTitle(tc.in); got != tc.want {
			t.Fatalf("sanitizeGeneratedTitle(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestPickFastTitleModel(t *testing.T) {
	models := []domain.ModelInfo{
		{ID: "agy-orchestrator", Name: "Orchestrator"},
		{ID: "gemini-3-pro", Name: "Gemini 3 Pro", IsDefault: true},
		{ID: "gemini-2.5-flash", Name: "Gemini 2.5 Flash"},
		{ID: "gemini-2.5-flash-lite", Name: "Gemini 2.5 Flash Lite"},
	}
	if got := pickFastTitleModel(models); got != "gemini-2.5-flash-lite" {
		t.Fatalf("pickFastTitleModel = %q, want gemini-2.5-flash-lite", got)
	}
	claudeModels := []domain.ModelInfo{
		{ID: "claude-opus-4-6", IsDefault: true},
		{ID: "claude-sonnet-4-5"},
		{ID: "claude-haiku-4-5"},
	}
	if got := pickFastTitleModel(claudeModels); got != "claude-haiku-4-5" {
		t.Fatalf("pickFastTitleModel(claude) = %q, want claude-haiku-4-5", got)
	}
}

func TestThreadGenerateTitleAndSettingsPersistence(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	root := t.TempDir()
	projDir := filepath.Join(root, "plain-proj")
	if err := os.MkdirAll(projDir, 0755); err != nil {
		t.Fatal(err)
	}

	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	codexFake := &fakeTitleAdapter{
		reply:  "优化侧边栏会话切换动画",
		models: []domain.ModelInfo{{ID: "gpt-5.3-codex", IsDefault: true}, {ID: "gpt-5-mini"}},
	}
	agyFake := &fakeTitleAdapter{
		reply:  "修复配额刷新周期",
		models: []domain.ModelInfo{{ID: "gemini-3-pro", IsDefault: true}, {ID: "gemini-2.5-flash"}},
	}
	dimFake := &fakeTitleAdapter{reply: "生成会话标题"}
	application, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": codexFake,
		"agy":   agyFake,
		"dim":   dimFake,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		application.Wait()
	}()

	call := func(method, cmdID string, in, out any) error {
		var b []byte
		if in != nil {
			var err error
			b, err = json.Marshal(in)
			if err != nil {
				t.Fatal(err)
			}
		}
		res, err := application.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	var proj domain.Project
	if err := call("project.import", "proj-title-001", ProjectParams{Path: projDir}, &proj); err != nil {
		t.Fatalf("project.import: %v", err)
	}
	var thr domain.Thread
	if err := call("thread.create", "thr-title-001", CreateParams{
		ProjectID: proj.ID,
		Title:     "初始占位标题",
		Runtime:   "codex",
		Model:     "gpt-5.3-codex",
	}, &thr); err != nil {
		t.Fatalf("thread.create: %v", err)
	}

	// 1. Default settings: TitleGenerator enabled, follows session runtime ("codex"), non-pooled low effort.
	var updated domain.Thread
	if err := call("thread.generate_title", "", GenerateTitleParams{
		ThreadID:      thr.ID,
		Prompt:        "请帮我给左侧边栏切换 session 加上丝滑的滑块与淡入动画",
		ExpectedTitle: "初始占位标题",
	}, &updated); err != nil {
		t.Fatalf("thread.generate_title default: %v", err)
	}
	if updated.Title != "优化侧边栏会话切换动画" {
		t.Fatalf("updated title = %q, want 优化侧边栏会话切换动画", updated.Title)
	}
	if len(codexFake.specs) != 1 {
		t.Fatalf("expected 1 codex title call, got %d", len(codexFake.specs))
	}
	sp := codexFake.specs[0]
	if sp.Thread.ID != "" || sp.Thread.Role != "title" || sp.Thread.Effort != domain.EffortLow {
		t.Fatalf("title spec must be non-pooled low-effort title role, got %+v", sp.Thread)
	}

	// 2. Configure explicit cross-runtime title generator model (agy / gemini-2.5-flash) and verify settings persistence.
	nextSettings := domain.DefaultRuntimeSettings()
	nextSettings.TitleGenerator = domain.TitleGeneratorConfig{
		Disabled: false,
		Runtime:  "agy",
		Model:    "gemini-2.5-flash",
	}
	var st SettingsState
	if err := call("settings.save", "save-tg-001", nextSettings, &st); err != nil {
		t.Fatalf("settings.save title generator: %v", err)
	}
	reloaded, err := LoadRuntimeSettings(root)
	if err != nil {
		t.Fatalf("LoadRuntimeSettings: %v", err)
	}
	if reloaded.TitleGenerator.Runtime != "agy" || reloaded.TitleGenerator.Model != "gemini-2.5-flash" || !reloaded.TitleGenerator.IsEnabled() {
		t.Fatalf("persisted TitleGenerator mismatch: %+v", reloaded.TitleGenerator)
	}

	// 3. ExpectedTitle guard prevents overwriting a manually renamed title.
	var renamed domain.Thread
	if err := call("thread.rename", "ren-title-001", RenameThreadParams{ThreadID: thr.ID, Title: "用户手动重命名"}, &renamed); err != nil {
		t.Fatalf("thread.rename: %v", err)
	}
	if renamed.Title != "用户手动重命名" {
		t.Fatalf("renamed title = %q, want 用户手动重命名", renamed.Title)
	}
	var guarded domain.Thread
	if err := call("thread.generate_title", "", GenerateTitleParams{
		ThreadID:      thr.ID,
		Prompt:        "调整配额自动刷新周期",
		ExpectedTitle: "优化侧边栏会话切换动画", // stale expected title
	}, &guarded); err != nil {
		t.Fatalf("thread.generate_title guarded: %v", err)
	}
	if guarded.Title != "用户手动重命名" {
		t.Fatalf("stale expectedTitle overwrote manual rename: got %q", guarded.Title)
	}
	if len(agyFake.specs) != 1 || agyFake.specs[0].Thread.Model != "gemini-2.5-flash" {
		t.Fatalf("expected agy/gemini-2.5-flash to be invoked, got %+v", agyFake.specs)
	}

	// 4. Force regenerate overwrites with explicit model even when Disabled=true.
	nextSettings.TitleGenerator.Disabled = true
	if err := call("settings.save", "save-tg-002", nextSettings, &st); err != nil {
		t.Fatalf("settings.save disable: %v", err)
	}
	var skipped domain.Thread
	if err := call("thread.generate_title", "", GenerateTitleParams{ThreadID: thr.ID, Prompt: "ignored"}, &skipped); err != nil {
		t.Fatalf("thread.generate_title disabled: %v", err)
	}
	if len(agyFake.specs) != 1 {
		t.Fatalf("disabled non-forced generate_title must not call adapter, got %d calls", len(agyFake.specs))
	}
	var forced domain.Thread
	if err := call("thread.generate_title", "", GenerateTitleParams{ThreadID: thr.ID, Prompt: "调整配额自动刷新周期", Force: true}, &forced); err != nil {
		t.Fatalf("thread.generate_title forced: %v", err)
	}
	if forced.Title != "修复配额刷新周期" {
		t.Fatalf("forced regenerate title = %q, want 修复配额刷新周期", forced.Title)
	}

	t.Run("Dim title model connection", func(t *testing.T) {
		settings := domain.DefaultRuntimeSettings()
		settings.TitleGenerator = domain.TitleGeneratorConfig{Runtime: "dim", Model: "local/title-mini"}
		settings.ModelProviders = []domain.CustomModelProvider{{
			ID: "local", Name: "Local", API: domain.ProviderAPIOpenAIResponses,
			BaseURL: "http://127.0.0.1:1234/v1", Enabled: true, Agents: []string{"dim"},
			Models: []domain.CustomModelEntry{{ID: "title-mini", Name: "Title Mini", Enabled: true}},
		}}
		if err := call("settings.save", "save-dim-title", settings, &st); err != nil {
			t.Fatal(err)
		}
		var result domain.Thread
		if err := call("thread.generate_title", "", GenerateTitleParams{ThreadID: thr.ID, Prompt: "测试标题生成"}, &result); err != nil {
			t.Fatal(err)
		}
		if result.Title != dimFake.reply || len(dimFake.specs) != 1 {
			t.Fatalf("Dim title %q, calls %d", result.Title, len(dimFake.specs))
		}
		spec := dimFake.specs[0]
		if _, model, ok := domain.ResolveCustomModel(spec.ModelProviders, spec.Thread.Runtime, spec.Thread.Model); !ok || model.ID != "title-mini" {
			t.Fatal("Dim title session cannot resolve its configured provider model")
		}
		proxy := application.providerProxy
		if proxy == nil || spec.ProxyBaseURL != proxy.BaseURL() || spec.ProxyToken != proxy.Token() {
			t.Fatal("Dim title session did not receive the active model bridge connection")
		}
		if spec.Thread.Role != "title" || spec.Thread.ID != "" || spec.Tools != nil || spec.Profile == nil || len(spec.Profile.MCPServers) != 0 {
			t.Fatal("Dim title generation needs an isolated session without workspace tools")
		}
	})
}
