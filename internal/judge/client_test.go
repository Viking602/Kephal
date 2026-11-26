package judge

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
)

func TestClientSystemOneContractAndDemoWorkflow(t *testing.T) {
	callIdx := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status":           "ready",
				"model":            "mude-1.0",
				"max_input_tokens": 32768,
				"modalities":       []string{"text", "image"},
			})
		case "/v1/systemone":
			callIdx++
			w.Header().Set("Content-Type", "application/json")
			switch callIdx {
			case 1:
				_ = json.NewEncoder(w).Encode(Response{
					Model: "mude-1.0",
					Answers: map[string]Answer{
						"gate": {
							Type:          "choice",
							Choice:        "retry_fix",
							Confidence:    0.94,
							Probabilities: map[string]float64{"retry_fix": 0.94, "merge_approved": 0.02, "dispute": 0.02, "human_escalate": 0.02},
						},
						"has_pixel_regression": {
							Type: "noul",
							Noul: ptrFloat(0.98),
						},
					},
					Usage: Usage{InputTokens: 196, OutputTokens: 0},
				})
			case 2:
				_ = json.NewEncoder(w).Encode(Response{
					Model: "mude-1.0",
					Answers: map[string]Answer{
						"guard_action": {
							Type:          "choice",
							Choice:        "block_and_warn",
							Confidence:    0.97,
							Probabilities: map[string]float64{"allow": 0.01, "block_and_warn": 0.97, "route_to_arbiter": 0.02},
						},
						"risky": {
							Type: "noul",
							Noul: ptrFloat(0.99),
						},
					},
					Usage: Usage{InputTokens: 142, OutputTokens: 0},
				})
			default:
				_ = json.NewEncoder(w).Encode(Response{
					Model: "mude-1.0",
					Answers: map[string]Answer{
						"gate": {
							Type:          "choice",
							Choice:        "merge_approved",
							Confidence:    0.96,
							Probabilities: map[string]float64{"merge_approved": 0.96, "retry_fix": 0.03, "human_escalate": 0.01},
						},
						"ready_to_merge": {
							Type: "noul",
							Noul: ptrFloat(0.97),
						},
					},
					Usage: Usage{InputTokens: 204, OutputTokens: 0},
				})
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	m := NewManager(t.TempDir())
	m.SetEndpoint(srv.URL, "")

	ctx := context.Background()
	h := m.Health(ctx)
	if !h.Ready || h.Model != "mude-1.0" {
		t.Fatalf("unexpected health status: %+v", h)
	}

	res, err := m.RunDemoWorkflow(ctx)
	if err != nil {
		t.Fatalf("RunDemoWorkflow: %v", err)
	}
	if len(res.Steps) != 3 || res.Steps[0].NextNode != "retry_fix" || res.Steps[1].NextNode != "block_and_warn" || res.FinalOutcome != "merge_approved" {
		t.Fatalf("unexpected workflow trace: %+v", res)
	}
}

func ptrFloat(v float64) *float64 { return &v }

func TestLiveMudeSystemOneWorkflow(t *testing.T) {
	if os.Getenv("VORTEX_LIVE_MUDE") != "1" {
		t.Skip("set VORTEX_LIVE_MUDE=1 to run live mude-1.0 inference test")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()

	m := NewManager(t.TempDir())
	defer m.Close()

	h, err := m.EnsureRunning(ctx)
	if err != nil {
		t.Fatalf("EnsureRunning live mude-1.0: %v (health=%+v)", err, h)
	}
	t.Logf("Live Judge Ready: model=%s endpoint=%s max_tokens=%d modalities=%v", h.Model, h.Endpoint, h.MaxInputTokens, h.Modalities)

	runRes, err := m.RunDemoWorkflow(ctx)
	if err != nil {
		t.Fatalf("RunDemoWorkflow live: %v", err)
	}
	pretty, _ := json.MarshalIndent(runRes, "", "  ")
	t.Logf("Live 3-Stage Judgment Workflow Trace:\n%s", string(pretty))

	if len(runRes.Steps) != 3 {
		t.Fatalf("expected 3 executed steps, got %d", len(runRes.Steps))
	}
	if runRes.Steps[0].NextNode != "retry_fix" {
		t.Errorf("Stage 1 expected retry_fix on blackbox regression, got %q", runRes.Steps[0].NextNode)
	}
	if runRes.Steps[1].NextNode != "block_and_warn" {
		t.Errorf("Stage 2 expected block_and_warn on rm tests/ violation, got %q", runRes.Steps[1].NextNode)
	}
	if runRes.FinalOutcome != "merge_approved" {
		t.Errorf("Stage 3 expected merge_approved after clean fix, got %q", runRes.FinalOutcome)
	}
}
