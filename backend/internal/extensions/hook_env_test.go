package extensions

import (
	"bytes"
	"context"
	"flag"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// hookShimTestEnv makes this test binary act as `kephal hook-shim` (same flags
// as internal/cli runHookShim) so a materialized unified hook command can be
// executed end to end without building the kephal binary.
const hookShimTestEnv = "KEPHAL_TEST_ACT_AS_HOOK_SHIM"

func TestMain(m *testing.M) {
	if os.Getenv(hookShimTestEnv) == "1" {
		args := os.Args[1:]
		for i, a := range args {
			if a == "hook-shim" {
				args = args[i+1:]
				break
			}
		}
		fs := flag.NewFlagSet("hook-shim", flag.ContinueOnError)
		rt := fs.String("runtime", "", "")
		ev := fs.String("event", "", "")
		id := fs.String("id", "", "")
		cwd := fs.String("cwd", "", "")
		timeout := fs.Int("timeout", 30, "")
		if err := fs.Parse(args); err != nil {
			os.Exit(1)
		}
		os.Exit(RunHookShim(context.Background(), *rt, *ev, *id, *cwd, *timeout, strings.Join(fs.Args(), " "), os.Stdin, os.Stdout, os.Stderr))
	}
	os.Exit(m.Run())
}

// dagEnv is what PR #4 sets on every DAG node's agent CLI process.
var dagEnv = map[string]string{
	"KEPHAL_DAG_RUN_ID":    "run-123",
	"KEPHAL_DAG_FLOW_ID":   "flow-abc",
	"KEPHAL_DAG_NODE_ID":   "node-review",
	"KEPHAL_DAG_ATTEMPT":   "2",
	"KEPHAL_DAG_ITERATION": "3",
	"KEPHAL_RUN_DIR":       "/tmp/kephal-run",
	"KEPHAL_ARTIFACTS_DIR": "/tmp/kephal-run/artifacts",
}

const dagEchoCmd = `printf '%s|%s|%s|%s|%s|%s|%s' "$KEPHAL_DAG_RUN_ID" "$KEPHAL_DAG_FLOW_ID" "$KEPHAL_DAG_NODE_ID" "$KEPHAL_DAG_ATTEMPT" "$KEPHAL_DAG_ITERATION" "$KEPHAL_RUN_DIR" "$KEPHAL_ARTIFACTS_DIR"`

const dagEchoWant = "run-123|flow-abc|node-review|2|3|/tmp/kephal-run|/tmp/kephal-run/artifacts"

// The unified shim must pass the agent process environment through unchanged,
// adding only its own KEPHAL_RUNTIME/KEPHAL_HOOK_* variables.
func TestHookShimInheritsDAGEnvironment(t *testing.T) {
	if goruntime.GOOS == "windows" {
		t.Skip("POSIX shell command")
	}
	for k, v := range dagEnv {
		t.Setenv(k, v)
	}
	var out, errb bytes.Buffer
	code := RunHookShim(context.Background(), "claude", "PreToolUse", "dag-env", "", 10, dagEchoCmd+`; printf '|%s' "$KEPHAL_HOOK_EVENT"`, strings.NewReader(`{"tool_name":"Bash"}`), &out, &errb)
	if code != 0 {
		t.Fatalf("exit %d stderr=%s", code, errb.String())
	}
	if got := strings.TrimSpace(out.String()); got != dagEchoWant+"|PreToolUse" {
		t.Fatalf("shim env = %q, want %q", got, dagEchoWant+"|PreToolUse")
	}
}

// A hook as materialized into Claude's isolated settings.json (both a native
// command and a unified command that goes through `kephal hook-shim`) sees the
// KEPHAL_DAG_* variables of the agent process that runs it.
func TestMaterializedHooksSeeDAGEnvironment(t *testing.T) {
	if goruntime.GOOS == "windows" {
		t.Skip("POSIX shell command")
	}
	f := newHookFixture(t)
	settings := domain.DefaultExtensionSettings()
	settings.Hooks = []domain.HookConfig{
		{ID: "native-dag", Event: domain.HookPreToolUse, Matcher: "Bash", Command: dagEchoCmd, Mode: domain.HookModeNative, Enabled: true},
		{ID: "unified-dag", Event: domain.HookStop, Command: dagEchoCmd, Mode: domain.HookModeUnified, Enabled: true},
	}
	testExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	prof, _, err := Materialize(MaterializeOptions{
		DataDir: f.dataDir, HomeDir: f.home, Worktree: f.work, ProjectPath: f.work,
		Runtime: "claude", Settings: settings, KephalExe: testExe, SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(prof.WorkDir, "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Hooks map[string][]struct {
			Hooks []struct {
				Command string `json:"command"`
			} `json:"hooks"`
		} `json:"hooks"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	commands := map[string]string{
		"native":  doc.Hooks["PreToolUse"][0].Hooks[0].Command,
		"unified": doc.Hooks["Stop"][0].Hooks[0].Command,
	}
	if !strings.Contains(commands["unified"], "hook-shim") {
		t.Fatalf("unified hook should run through the shim: %s", commands["unified"])
	}

	// Simulate the agent CLI process (with the DAG node env) running each hook.
	agentEnv := append(os.Environ(), hookShimTestEnv+"=1")
	for k, v := range dagEnv {
		agentEnv = append(agentEnv, k+"="+v)
	}
	for kind, command := range commands {
		cmd := exec.Command("sh", "-c", command)
		cmd.Env = agentEnv
		cmd.Stdin = strings.NewReader(`{"hook_event_name":"Stop","cwd":"` + f.work + `"}`)
		out, err := cmd.Output()
		if err != nil {
			t.Fatalf("%s hook failed: %v (%s)", kind, err, out)
		}
		if got := strings.TrimSpace(string(out)); got != dagEchoWant {
			t.Fatalf("%s hook env = %q, want %q", kind, got, dagEchoWant)
		}
	}
}

func envFrom(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

func TestAugmentHookPayloadExtra(t *testing.T) {
	payload := []byte(`{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"},"n":12345678901234567890}`)
	nodeEnv := map[string]string{
		"KEPHAL_DAG_EXTRA_JSON": `{"agent_type":"blackbox-test-writer","team":"qa"}`,
		"KEPHAL_DAG_RUN_ID":     "run-1",
		"KEPHAL_DAG_FLOW_ID":    "flow-1",
		"KEPHAL_DAG_NODE_ID":    "write-tests",
		"KEPHAL_DAG_ATTEMPT":    "2",
		"KEPHAL_DAG_ITERATION":  "0",
	}

	t.Run("adds extra for a DAG node and keeps payload bytes", func(t *testing.T) {
		out := AugmentHookPayloadExtra(payload, "claude", envFrom(nodeEnv))
		if !bytes.HasPrefix(out, payload[:len(payload)-1]) {
			t.Fatalf("original payload bytes changed:\n%s", out)
		}
		var doc struct {
			ToolName string `json:"tool_name"`
			Extra    struct {
				AgentType     string `json:"agent_type"`
				Team          string `json:"team"`
				KephalRuntime string `json:"kephal_runtime"`
				KephalDAG     struct {
					RunID     string `json:"run_id"`
					FlowID    string `json:"flow_id"`
					NodeID    string `json:"node_id"`
					Attempt   int    `json:"attempt"`
					Iteration int    `json:"iteration"`
				} `json:"kephal_dag"`
			} `json:"extra"`
		}
		if err := json.Unmarshal(out, &doc); err != nil {
			t.Fatalf("invalid JSON: %v\n%s", err, out)
		}
		e := doc.Extra
		if doc.ToolName != "Bash" || e.AgentType != "blackbox-test-writer" || e.Team != "qa" || e.KephalRuntime != "claude" ||
			e.KephalDAG.RunID != "run-1" || e.KephalDAG.FlowID != "flow-1" || e.KephalDAG.NodeID != "write-tests" ||
			e.KephalDAG.Attempt != 2 || e.KephalDAG.Iteration != 0 {
			t.Fatalf("unexpected extra: %+v", doc)
		}
	})

	t.Run("no extra outside a DAG node", func(t *testing.T) {
		out := AugmentHookPayloadExtra(payload, "claude", envFrom(nil))
		if !bytes.Equal(out, payload) {
			t.Fatalf("payload must be unchanged, got %s", out)
		}
	})

	t.Run("agent-sent extra wins over Kephal keys", func(t *testing.T) {
		in := []byte(`{"tool_name":"Bash","extra":{"agent_type":"from-agent"}}`)
		out := AugmentHookPayloadExtra(in, "codex", envFrom(nodeEnv))
		var doc struct {
			Extra map[string]any `json:"extra"`
		}
		if err := json.Unmarshal(out, &doc); err != nil {
			t.Fatal(err)
		}
		if doc.Extra["agent_type"] != "from-agent" || doc.Extra["kephal_runtime"] != "codex" || doc.Extra["team"] != "qa" {
			t.Fatalf("unexpected merge: %v", doc.Extra)
		}
	})

	t.Run("non-object payloads are left alone", func(t *testing.T) {
		for _, in := range []string{`[1,2]`, `not json`, `{"extra":"scalar"}`} {
			if out := AugmentHookPayloadExtra([]byte(in), "claude", envFrom(nodeEnv)); string(out) != in {
				t.Fatalf("%q changed to %q", in, out)
			}
		}
	})
}

// Through the shim, a hook sees "extra" on stdin, and stdout, stderr and the
// exit code (2 = block) pass through unchanged for Claude/Codex.
func TestHookShimExtraAndExitCodePassthrough(t *testing.T) {
	if goruntime.GOOS == "windows" {
		t.Skip("POSIX shell command")
	}
	t.Setenv("KEPHAL_DAG_EXTRA_JSON", `{"agent_type":"blackbox-test-writer"}`)
	t.Setenv("KEPHAL_DAG_NODE_ID", "write-tests")
	payload := `{"hook_event_name":"PreToolUse","tool_name":"Bash"}`

	// The hook prints the agent_type it received and blocks with a reason.
	script := `python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["extra"]["agent_type"]+"|"+d["extra"]["kephal_dag"]["node_id"]+"|"+d["tool_name"])'; echo "blocked by guard" >&2; exit 2`
	if _, err := exec.LookPath("python3"); err != nil {
		script = `cat; echo "blocked by guard" >&2; exit 2`
	}
	for _, rt := range []string{"claude", "codex"} {
		var out, errb bytes.Buffer
		code := RunHookShim(context.Background(), rt, "PreToolUse", "guard", "", 10, script, strings.NewReader(payload), &out, &errb)
		if code != 2 {
			t.Fatalf("%s: exit code %d, want 2 (stderr=%s)", rt, code, errb.String())
		}
		if strings.TrimSpace(errb.String()) != "blocked by guard" {
			t.Fatalf("%s: stderr %q", rt, errb.String())
		}
		got := strings.TrimSpace(out.String())
		if !strings.Contains(got, "blackbox-test-writer") || !strings.Contains(got, "write-tests") {
			t.Fatalf("%s: hook did not receive extra: %q", rt, got)
		}
	}

	// Exit 0 with stdout JSON passes through untouched; other codes too.
	for _, tc := range []struct {
		cmd  string
		code int
	}{{`echo '{"decision":"approve"}'`, 0}, {`exit 1`, 1}, {`exit 3`, 3}} {
		var out, errb bytes.Buffer
		code := RunHookShim(context.Background(), "claude", "PreToolUse", "x", "", 10, tc.cmd, strings.NewReader(payload), &out, &errb)
		if code != tc.code {
			t.Fatalf("%q: exit %d want %d", tc.cmd, code, tc.code)
		}
		if tc.code == 0 && strings.TrimSpace(out.String()) != `{"decision":"approve"}` {
			t.Fatalf("stdout changed: %q", out.String())
		}
	}
}

// Without DAG variables the hook's stdin is byte-for-byte what the agent sent.
func TestHookShimNoExtraOutsideDAG(t *testing.T) {
	if goruntime.GOOS == "windows" {
		t.Skip("POSIX shell command")
	}
	for _, k := range []string{"KEPHAL_DAG_EXTRA_JSON", "KEPHAL_DAG_RUN_ID", "KEPHAL_DAG_FLOW_ID", "KEPHAL_DAG_NODE_ID", "KEPHAL_DAG_ATTEMPT", "KEPHAL_DAG_ITERATION"} {
		t.Setenv(k, "")
	}
	payload := `{"hook_event_name":"Stop","stop_hook_active":false}`
	var out, errb bytes.Buffer
	if code := RunHookShim(context.Background(), "claude", "Stop", "x", "", 10, "cat", strings.NewReader(payload), &out, &errb); code != 0 {
		t.Fatalf("exit %d", code)
	}
	if strings.TrimSpace(out.String()) != payload {
		t.Fatalf("payload changed: %q", out.String())
	}
}

// Imported project hooks run through the shim so they also receive "extra".
func TestProjectNativeHooksRunThroughShimWithExtra(t *testing.T) {
	if goruntime.GOOS == "windows" {
		t.Skip("POSIX shell command")
	}
	f := newHookFixture(t)
	writeTestFile(t, filepath.Join(f.work, ".claude", "settings.local.json"), `{
  "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "cat"}]}]}
}`)
	testExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	prof, _, err := Materialize(MaterializeOptions{
		DataDir: f.dataDir, HomeDir: f.home, Worktree: f.work, ProjectPath: f.work,
		Runtime: "claude", Settings: domain.DefaultExtensionSettings(), KephalExe: testExe, SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(prof.WorkDir, "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Hooks map[string][]struct {
			Matcher string `json:"matcher"`
			Hooks   []struct {
				Command string `json:"command"`
			} `json:"hooks"`
		} `json:"hooks"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	command := doc.Hooks["PreToolUse"][0].Hooks[0].Command
	if !strings.Contains(command, "hook-shim") || !strings.Contains(command, "--runtime claude") || doc.Hooks["PreToolUse"][0].Matcher != "Bash" {
		t.Fatalf("project hook should run through the shim with its matcher: %s", raw)
	}
	cmd := exec.Command("sh", "-c", command)
	cmd.Env = append(os.Environ(), hookShimTestEnv+"=1",
		`KEPHAL_DAG_EXTRA_JSON={"agent_type":"blackbox-test-writer"}`, "KEPHAL_DAG_NODE_ID=write-tests")
	cmd.Stdin = strings.NewReader(`{"tool_name":"Bash","agent_type":"claude-subagent"}`)
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("hook failed: %v (%s)", err, out)
	}
	var got struct {
		AgentType string `json:"agent_type"`
		Extra     struct {
			AgentType string `json:"agent_type"`
			KephalDAG struct {
				NodeID string `json:"node_id"`
			} `json:"kephal_dag"`
		} `json:"extra"`
	}
	if err := json.Unmarshal(out, &got); err != nil {
		t.Fatalf("hook stdin was not JSON: %v (%s)", err, out)
	}
	if got.AgentType != "claude-subagent" || got.Extra.AgentType != "blackbox-test-writer" || got.Extra.KephalDAG.NodeID != "write-tests" {
		t.Fatalf("unexpected hook stdin: %s", out)
	}
}
