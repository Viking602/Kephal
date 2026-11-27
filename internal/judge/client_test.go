package judge

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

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
