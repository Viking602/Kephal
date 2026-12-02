package dim

import (
	"context"
	"errors"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func sendTestTimeline(send func(string, any), sessionID, branchID, id string, seq int, kind string, data any) {
	typ, name, _ := strings.Cut(kind, "/")
	send("session.event", map[string]any{
		"sessionId": sessionID, "branchId": branchID,
		"event": map[string]any{"id": id, "sequence": seq, "type": typ, "name": name, "data": data},
	})
}

func sendTestTurnStart(send func(string, any), sessionID, branchID, turnID, inputID string) {
	sendTestTimeline(send, sessionID, branchID, turnID+"-start", 100, "turn/start", map[string]any{"turn_id": turnID})
	sendTestTimeline(send, sessionID, branchID, inputID+"-consumed", 101, "input/consumed", map[string]any{"input_id": inputID})
}

func TestResumeReceivesAttachReplayAndWaitsForSubmittedTurn(t *testing.T) {
	srv := startMockDimServer(t, "resume", 4)
	const sessionID, branchID = "resumed", "conversation"
	questionCall := map[string]any{
		"id": "question-call", "name": "ask_user",
		"input": map[string]any{"questions": []any{map[string]any{
			"id": "continue", "question": "Continue?",
			"options": []any{map[string]any{"label": "Yes"}, map[string]any{"label": "No"}},
		}}},
	}
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		branch, _ := params["branchId"].(string)
		switch method {
		case "session.attach":
			srv.replyOK(conn, id, map[string]any{
				"sessionId": sessionID, "running": true,
				"defaultBranch": map[string]any{"branchId": branchID, "sequence": 6},
			})
			approval := map[string]any{
				"sessionId": sessionID, "branchId": branchID, "requestId": "replay-approval",
				"call": map[string]any{"name": "exec"}, "reason": "Waiting for approval",
			}
			send("approval.request", approval)
			send("approval.request", approval)
		case "session.branches":
			srv.replyOK(conn, id, map[string]any{"branches": []any{
				map[string]any{"branchId": branchID, "state": "open"},
				map[string]any{"branchId": "background", "state": "open"},
				map[string]any{"branchId": "ended-branch", "state": "ended"},
			}})
		case "session.question.pending":
			if branch == "background" {
				srv.replyOK(conn, id, map[string]any{"through": 6, "batches": []any{map[string]any{
					"eventId": "child-question", "requestId": "child-request", "calls": []any{questionCall},
				}}})
				return
			}
			if branch != branchID {
				t.Errorf("expected question inventory for %q, got %q", branchID, branch)
			}
			if _, continuation := params["after"]; !continuation {
				// Overlap the live stream and snapshot, including a question already answered at the cutoff.
				sendTestTimeline(send, sessionID, branchID, "old-question", 7, "step/tool-call",
					map[string]any{"request_id": "old-request", "calls": []any{questionCall}})
				sendTestTimeline(send, sessionID, branchID, "settled-question", 8, "step/tool-call",
					map[string]any{"request_id": "settled-request", "calls": []any{questionCall}})
				sendTestTimeline(send, sessionID, branchID, "settled-result", 9, "step/tool-result",
					map[string]any{"request_id": "settled-request", "call_event_id": "settled-question",
						"results": []any{map[string]any{"call_id": "question-call"}}})
				srv.replyOK(conn, id, map[string]any{"through": 9, "next": map[string]any{"position": 7}})
				return
			}
			if params["through"] != float64(9) {
				t.Errorf("question page must reuse snapshot cutoff, got %v", params)
			}
			srv.replyOK(conn, id, map[string]any{"through": 9, "batches": []any{map[string]any{
				"eventId": "old-question", "requestId": "old-request", "calls": []any{questionCall},
			}}})
		case "session.submit":
			srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "current-input"}})
			sendTestTimeline(send, sessionID, "background", "other-end", 10, "turn/end",
				map[string]any{"turn_id": "other", "status": "completed"})
			sendTestTimeline(send, sessionID, branchID, "old-text", 10, "step/text",
				map[string]any{"turn_id": "old", "request_id": "old-request", "delta": "old turn"})
			sendTestTimeline(send, sessionID, branchID, "old-end", 11, "turn/end",
				map[string]any{"turn_id": "old", "status": "completed"})
		case "approval.respond", "session.question.respond":
			expected := branchID
			if params["requestId"] == "child-request" {
				expected = "background"
			}
			if branch != expected {
				t.Errorf("expected %s on branch %q, got %q", method, expected, branch)
			}
			srv.replyOK(conn, id, map[string]any{})
			methods := srv.recordedMethods()
			questionsAnswered := 0
			for _, method := range methods {
				if method == "session.question.respond" {
					questionsAnswered++
				}
			}
			if !slices.Contains(methods, "approval.respond") || questionsAnswered != 2 {
				return
			}
			sendTestTurnStart(send, sessionID, branchID, "current", "current-input")
			send("session.model.progress", map[string]any{
				"sessionId": sessionID, "branchId": "background", "turnId": "other", "text": "background branch",
			})
			sendTestTimeline(send, sessionID, branchID, "current-text", 102, "step/text",
				map[string]any{"turn_id": "current", "request_id": "current-request", "delta": "current turn"})
			sendTestTimeline(send, sessionID, branchID, "current-end", 103, "turn/end",
				map[string]any{"turn_id": "current", "status": "completed"})
		default:
			srv.replyOK(conn, id, map[string]any{})
		}
	}
	controls := make(chan agent.Control, 4)
	sink := &mockSink{approvalHook: func(req agent.ApprovalRequest) {
		decision := "allow_once"
		if req.Method == "item/tool/requestUserInput" {
			decision = `answer:{"continue":["Yes"]}`
		}
		controls <- agent.Control{Kind: "approval", ID: req.ID, Decision: decision}
	}}
	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()
	ctx, cancel := context.WithTimeout(agent.WithDataDir(context.Background(), t.TempDir()), 5*time.Second)
	defer cancel()
	out := ad.Execute(ctx, agent.Spec{
		Thread: domain.Thread{Runtime: "dim", ProviderID: sessionID},
		Run:    domain.Run{Input: "continue"},
	}, sink, controls)
	if out.State != domain.Completed || sink.combinedText("assistant") != "current turn" {
		t.Fatalf("expected only the submitted turn, got %+v with text %q", out, sink.combinedText("assistant"))
	}
	if len(sink.approvals) != 3 || !slices.Equal(sink.startedTurns, []string{"current"}) {
		t.Fatalf("unexpected approval or start replay: approvals=%+v starts=%v", sink.approvals, sink.startedTurns)
	}
}

func TestNotificationBurstBeforeSubmitReplyAndSocketClose(t *testing.T) {
	srv := startMockDimServer(t, "burst", 4)
	const deltas = 400
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		switch method {
		case "session.create":
			srv.replyOK(conn, id, map[string]any{"sessionId": "burst-session"})
		case "session.submit":
			sendTestTurnStart(send, "burst-session", "main", "burst-turn", "burst-input")
			for i := range deltas {
				sendTestTimeline(send, "burst-session", "main", "delta", 102+i, "step/text",
					map[string]any{"turn_id": "burst-turn", "request_id": "burst-request", "delta": "x"})
			}
			sendTestTimeline(send, "burst-session", "main", "end", 102+deltas, "turn/end",
				map[string]any{"turn_id": "burst-turn", "status": "completed"})
			srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "burst-input"}})
			_ = conn.Close()
		default:
			srv.replyOK(conn, id, map[string]any{})
		}
	}
	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()
	ctx, cancel := context.WithTimeout(agent.WithDataDir(context.Background(), t.TempDir()), 5*time.Second)
	defer cancel()
	sink := &mockSink{}
	out := ad.Execute(ctx, agent.Spec{Thread: domain.Thread{Runtime: "dim"}, Run: domain.Run{Input: "burst"}}, sink, nil)
	if out.State != domain.Completed || sink.combinedText("assistant") != strings.Repeat("x", deltas) {
		t.Fatalf("expected completed turn with all %d deltas, got %+v and %d deltas", deltas, out, len(sink.combinedText("assistant")))
	}
}

func TestAcceptedSteerCanStartTheNextTurn(t *testing.T) {
	srv := startMockDimServer(t, "steer-next", 4)
	const sessionID = "steer-session"
	controls := make(chan agent.Control, 1)
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		switch method {
		case "session.create":
			srv.replyOK(conn, id, map[string]any{"sessionId": sessionID})
		case "session.submit":
			if params["mode"] == "queue" {
				srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "initial-input"}})
				sendTestTurnStart(send, sessionID, "main", "initial-turn", "initial-input")
				controls <- agent.Control{Kind: "steer", Text: "continue with the new detail"}
				return
			}
			srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "steer-input"}})
			sendTestTimeline(send, sessionID, "main", "first-end", 102, "turn/end",
				map[string]any{"turn_id": "initial-turn", "status": "completed"})
			time.AfterFunc(250*time.Millisecond, func() {
				sendTestTurnStart(send, sessionID, "main", "steered-turn", "steer-input")
				sendTestTimeline(send, sessionID, "main", "steered-text", 103, "step/text",
					map[string]any{"turn_id": "steered-turn", "request_id": "request", "delta": "steered reply"})
				sendTestTimeline(send, sessionID, "main", "steered-end", 104, "turn/end",
					map[string]any{"turn_id": "steered-turn", "status": "completed"})
			})
		default:
			srv.replyOK(conn, id, map[string]any{})
		}
	}
	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()
	ctx, cancel := context.WithTimeout(agent.WithDataDir(context.Background(), t.TempDir()), 5*time.Second)
	defer cancel()
	sink := &mockSink{}
	out := ad.Execute(ctx, agent.Spec{Thread: domain.Thread{Runtime: "dim"}, Run: domain.Run{Input: "first"}}, sink, controls)
	if out.State != domain.Completed || !slices.Equal(sink.startedTurns, []string{"initial-turn", "steered-turn"}) || sink.combinedText("assistant") != "steered reply" {
		t.Fatalf("expected the accepted steer to finish, got %+v, starts %v, text %q", out, sink.startedTurns, sink.combinedText("assistant"))
	}
}

func TestNotificationOverflowIsScopedToItsSubscription(t *testing.T) {
	conn, peer := net.Pipe()
	defer peer.Close()
	client := newRPCClient(conn)
	defer client.Close()
	slow, unsub := client.Subscribe("slow")
	defer unsub()
	other, unsub := client.Subscribe("other")
	defer unsub()
	for range maxPendingNotifications + 1 {
		client.dispatchLine([]byte(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"slow"}}`))
	}
	client.dispatchLine([]byte(`{"jsonrpc":"2.0","method":"session.closed","params":{"sessionId":"other"}}`))
	queued, err := slow.drain()
	if len(queued) != maxPendingNotifications || !errors.Is(err, errNotificationOverflow) {
		t.Fatalf("expected explicit notification overflow after %d notices, got %d and %v", maxPendingNotifications, len(queued), err)
	}
	if got, err := other.next(); err != nil || got.Method != "session.closed" || client.IsClosed() {
		t.Fatalf("other session lost its notification: got %+v, %v", got, err)
	}
}
