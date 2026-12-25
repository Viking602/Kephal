#!/usr/bin/env python3
"""Isolated HTTP/SSE fixture for opencode_test.zig."""
import base64
import json
import os
import queue
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

cmd = sys.argv[1]
if cmd != "serve":
    print({"--version": "opencode v2.5.1", "models": "fake/model-a\nfake/model-b", "auth": "[]"}[cmd])
    sys.exit()

# The Windows one-shot wrapper passes its own directory. POSIX fixtures
# place the executable beside their log directory.
log = Path(os.environ["OC_TEST_LOG"]) if os.name == "nt" else Path(__file__).resolve().parent / "log"
(log / "pid").write_text(str(os.getpid()))
(log / "env.txt").write_text("".join(f"{k}={v}\n" for k, v in os.environ.items() if k.startswith("XDG_")))
if "OPENCODE_CONFIG_CONTENT" in os.environ:
    (log / "config_content.json").write_text(os.environ["OPENCODE_CONFIG_CONTENT"])
auth = base64.b64encode(("opencode:" + os.environ["OPENCODE_PASSWORD"]).encode()).decode()
sid = "ses_fake1"
events = queue.Queue()


def emit(kind, **fields):
    events.put(json.dumps({"type": kind, "data": {"sessionID": sid, **fields}}))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        global events
        if self.headers.get("Authorization") != "Basic " + auth:
            return self.send_error(401)
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with (log / "requests.jsonl").open("a") as out:
            print(json.dumps([self.command, self.path, body], separators=(",", ":")), file=out)
        if self.path == "/api/event":
            events = q = queue.Queue()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            while True:
                msg = q.get()
                data = ("data: " + msg + "\n\n").encode()
                for chunk in (data[:10], data[10:]):
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                if "execution.succeeded" in msg:
                    if os.getenv("OC_TEST_ONESHOT"):
                        self.server.shutdown()
                    return
        result = {"id": sid}
        if self.path.endswith("/prompt"):
            if "delivery" in body:
                if (self.path != f"/api/session/{sid}/prompt" or body["delivery"] != "steer"
                        or body.get("resume") is not False or not body.get("id", "").startswith("msg_kephal_")):
                    return self.send_error(400)
                if body["text"] == "drop once" and not (log / "dropped").exists():
                    (log / "dropped").write_text(body["id"])
                    self.close_connection = True
                    return
                if body["text"] == "queued guidance" and not (log / "rejected").exists():
                    (log / "rejected").write_text(body["id"])
                    return self.send_error(409)
                result = {"type": "user", "sessionID": sid, "id": body["id"],
                          "delivery": "steer", "payload": {"text": body["text"]}}
                emit("session.inbox.delivered", inboxID=body["id"])
                emit("session.text.delta", assistantMessageID=body["id"], delta="followed " + body["text"])
                if body["text"] == "queued guidance":
                    emit("session.execution.succeeded")
            elif "PROMPT_STEER" in body["text"]:
                emit("session.text.delta", delta="before steering")
            elif "PROMPT_HANG" in body["text"]:
                child = subprocess.Popen(["sleep", "300"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                (log / "grandchild.pid").write_text(str(child.pid))
            elif "PROMPT_ONE" in body["text"]:
                emit("session.reasoning.delta", delta="thinking hard")
                emit("session.text.delta", delta="before tool")
                emit("session.text.ended", text="before tool")
                emit("session.tool.input.started", id="call_1", name="bash")
                emit("permission.asked", id="perm-1", action="execute", resources=["ls"])
            else:
                emit("session.text.delta", delta="second answer")
                emit("session.execution.succeeded")
        elif self.path.endswith("/permission/perm-1/reply"):
            emit("session.tool.success", id="call_1", content=[])
            emit("session.text.delta", ordinal=1, delta="after tool " + ("allowed" if body["decision"] == "once" else "refused"))
            emit("session.execution.succeeded")
        data = json.dumps({"data": result}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Keep-Alive", "timeout=5")
        self.end_headers()
        self.wfile.write(data)

    do_POST = do_PUT = do_GET


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print("server listening on http://127.0.0.1:%d" % server.server_port, flush=True)
server.serve_forever()
