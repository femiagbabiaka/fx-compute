import http.server
import json
import sys


def sse_event(obj):
    return f"data: {json.dumps(obj)}\n\n".encode("utf-8")


def sse_tool_call(model, call_id, name, arguments):
    chunks = [
        sse_event({
            "id": f"chatcmpl-{call_id}",
            "object": "chat.completion.chunk",
            "model": model,
            "choices": [{
                "index": 0,
                "delta": {
                    "role": "assistant",
                    "tool_calls": [{
                        "index": 0,
                        "id": call_id,
                        "type": "function",
                        "function": {
                            "name": name,
                            "arguments": json.dumps(arguments),
                        },
                    }],
                },
                "finish_reason": None,
            }],
        }),
        sse_event({
            "id": f"chatcmpl-{call_id}",
            "object": "chat.completion.chunk",
            "model": model,
            "choices": [{
                "index": 0,
                "delta": {},
                "finish_reason": "tool_calls",
            }],
            "usage": {"prompt_tokens": 42, "completion_tokens": 18, "total_tokens": 60},
        }),
        b"data: [DONE]\n\n",
    ]
    return b"".join(chunks)


def sse_text(model, msg_id, text):
    chunks = [
        sse_event({
            "id": msg_id,
            "object": "chat.completion.chunk",
            "model": model,
            "choices": [{
                "index": 0,
                "delta": {"role": "assistant", "content": text},
                "finish_reason": None,
            }],
        }),
        sse_event({
            "id": msg_id,
            "object": "chat.completion.chunk",
            "model": model,
            "choices": [{
                "index": 0,
                "delta": {},
                "finish_reason": "stop",
            }],
            "usage": {"prompt_tokens": 55, "completion_tokens": 25, "total_tokens": 80},
        }),
        b"data: [DONE]\n\n",
    ]
    return b"".join(chunks)


RETRY_SEEN = set()


class MockLlmHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        payload = json.loads(body.decode("utf-8"))
        model = payload.get("model", "unknown-model")
        messages = payload.get("messages", [])
        tools = payload.get("tools", [])
        auth = self.headers.get("Authorization", "")
        session_hdr = self.headers.get("x-opencode-session", "")

        sys_msgs = [m for m in messages if m.get("role") == "system"]
        sys_text = "\n".join(str(m.get("content", "")) for m in sys_msgs)
        has_manifest = "Workspace files:" in sys_text

        user_msgs = [m for m in messages if m.get("role") == "user"]
        tool_msgs = [m for m in messages if m.get("role") == "tool"]
        last_user = ""
        if user_msgs:
            content = user_msgs[-1].get("content", "")
            last_user = content if isinstance(content, str) else json.dumps(content)

        tool_names = [t.get("function", {}).get("name") for t in tools]
        expected_tools = {"write"} if "Workspace files:\n(empty)" in sys_text else {"read", "write", "edit", "glob", "grep"}
        if set(tool_names) < expected_tools:
            self.send_response(400)
            self.end_headers()
            self.wfile.write(f"missing expected tools: {tool_names}".encode("utf-8"))
            return
        if "Workspace files:\n(empty)" in sys_text and set(tool_names) != {"write"}:
            self.send_response(400)
            self.end_headers()
            self.wfile.write(f"unexpected tools on empty VFS: {tool_names}".encode("utf-8"))
            return

        if "RETRY_TEST" in last_user and session_hdr not in RETRY_SEEN:
            RETRY_SEEN.add(session_hdr)
            self.send_response(429)
            self.send_header("Retry-After", "0")
            self.send_header("Content-Type", "application/json")
            msg = b'{"error":"rate_limited"}'
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)
            return

        if "RETRY_TEST" in last_user:
            resp = sse_text(model, "chatcmpl-retry-ok", f"Retry succeeded: manifest={has_manifest}")
        elif "CONTINUE_TEST" in last_user:
            if len(tool_msgs) == 0:
                resp = sse_tool_call(model, "call_cont_write", "write", {
                    "path": "step1.txt",
                    "content": "step1-done\n",
                })
            else:
                resp = sse_text(model, "chatcmpl-cont-1", "Step 1 done")
        elif "Continue from where you left off." in last_user:
            resp = sse_text(model, "chatcmpl-cont-2", f"Continued and finished! manifest={has_manifest}")
        elif "TURN1" in last_user:
            if len(tool_msgs) == 0:
                resp = sse_tool_call(model, "call_t1_write", "write", {
                    "path": "src/greeting.txt",
                    "content": "hello from turn 1 (draft)\n",
                })
            elif len(tool_msgs) == 1:
                resp = sse_tool_call(model, "call_t1_edit", "edit", {
                    "path": "src/greeting.txt",
                    "old_text": "(draft)",
                    "new_text": "(persisted via Fastly KV)",
                })
            else:
                resp = sse_text(
                    model,
                    "chatcmpl-t1-final",
                    f"Turn 1 complete: model={model} auth={'ok' if 'Bearer sk-local-mock-key' in auth else 'missing'} manifest={has_manifest}",
                )
        elif "TURN2" in last_user:
            prior_turn_present = len(user_msgs) >= 2 and any("TURN1" in str(m.get("content", "")) for m in user_msgs[:-1])
            t2_tools = [m for m in tool_msgs if str(m.get("tool_call_id", "")).startswith("call_t2_")]
            if len(t2_tools) == 0:
                resp = sse_tool_call(model, "call_t2_glob", "glob", {"pattern": "src/*.txt"})
            elif len(t2_tools) == 1:
                resp = sse_tool_call(model, "call_t2_grep", "grep", {"pattern": "fastly kv", "case_insensitive": True})
            elif len(t2_tools) == 2:
                resp = sse_tool_call(model, "call_t2_read", "read", {"path": "src/greeting.txt"})
            else:
                glob_content = str(t2_tools[0].get("content", "")).strip()
                grep_content = str(t2_tools[1].get("content", "")).strip()
                file_content = str(t2_tools[2].get("content", "")).strip()
                resp = sse_text(
                    model,
                    "chatcmpl-t2-final",
                    f"Turn 2 complete: model={model} prior_history={prior_turn_present} glob=[{glob_content}] grep=[{grep_content}] content=[{file_content}]",
                )
        else:
            resp = sse_text(model, "chatcmpl-default", f"Echo: model={model} {last_user}")

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18080
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), MockLlmHandler)
    print(f"mock_llm listening on 127.0.0.1:{port}", flush=True)
    server.serve_forever()
