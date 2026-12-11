import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request


CALLER_TOKEN = "local-caller-secret"


def http_raw(method, url, body=None, headers=None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    hdrs = dict(headers or {})
    if data is not None:
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    t0 = time.perf_counter()
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            raw = resp.read().decode("utf-8")
            return resp.status, resp.headers.get("Content-Type", ""), raw, elapsed_ms
    except urllib.error.HTTPError as e:
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        raw = e.read().decode("utf-8", errors="replace")
        return e.code, e.headers.get("Content-Type", ""), raw, elapsed_ms


def parse_sse(raw):
    events = []
    current_event = None
    for line in raw.splitlines():
        if line.startswith("event: "):
            current_event = line[len("event: "):].strip()
        elif line.startswith("data: "):
            data = json.loads(line[len("data: "):])
            events.append((current_event, data))
            current_event = None
    return events


def wait_for_health(url, timeout_s=15.0):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            status, _, raw, ms = http_raw("GET", url)
            if status == 200:
                return status, json.loads(raw), ms
        except Exception:
            time.sleep(0.1)
    raise RuntimeError(f"Timed out waiting for {url}")


def main():
    wasm_path = os.path.abspath("zig-out/bin/fx-compute.wasm")
    if not os.path.exists(wasm_path):
        raise RuntimeError(f"Missing {wasm_path}")

    mock_proc = subprocess.Popen(
        [sys.executable, "test/mock_llm.py", "18080"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    viceroy_proc = subprocess.Popen(
        ["viceroy", "-C", "fastly.toml", "--addr", "127.0.0.1:7676", "--log-stderr", wasm_path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    try:
        auth_headers = {"Authorization": f"Bearer {CALLER_TOKEN}"}

        status, health, health_ms = wait_for_health("http://127.0.0.1:7676/v1/health")
        print(f"GET /v1/health -> {status} ({health_ms:.1f} ms): {health}", flush=True)
        assert status == 200 and health.get("status") == "ok"

        s_unauth, _, raw_unauth, unauth_ms = http_raw("POST", "http://127.0.0.1:7676/v1/run", {
            "session_id": "unauth-test",
            "prompt": "should fail",
        })
        print(f"POST /v1/run (no auth) -> {s_unauth} ({unauth_ms:.1f} ms): {raw_unauth}", flush=True)
        assert s_unauth == 401, f"Expected 401 without bearer token, got {s_unauth}: {raw_unauth}"

        session_id = f"sess-{int(time.time())}"

        s1, _, raw1, t1_ms = http_raw("POST", "http://127.0.0.1:7676/v1/run", {
            "session_id": session_id,
            "prompt": "TURN1: create and edit src/greeting.txt",
            "files": {"README.md": "# seed workspace\n"},
        }, headers=auth_headers)
        r1 = json.loads(raw1)
        print(f"POST /v1/run (Turn 1 JSON, Config Store model) -> {s1} ({t1_ms:.1f} ms): {json.dumps(r1)}", flush=True)
        assert s1 == 200, f"Turn 1 failed: {r1}"
        assert r1["model"] == "config-default-model", f"Config Store model not loaded: {r1}"
        assert r1["status"] == "completed"
        assert "model=config-default-model" in r1["reply"], f"Model not sent to LLM: {r1}"
        assert "manifest=True" in r1["reply"], f"Workspace manifest missing: {r1}"
        assert "auth=ok" in r1["reply"], f"Secret Store LLM key missing: {r1}"
        assert r1["tool_calls"] == 2
        assert "src/greeting.txt" in r1["files_written"]
        assert r1["history_turns"] == 1
        assert r1["journal_events"] >= 5, f"Expected mid-turn + commit journal events, got {r1}"
        assert r1["checkpoint_bytes"] > 0
        assert r1["journal_generation"] is not None

        s_cas, _, raw_cas, cas_ms = http_raw("POST", "http://127.0.0.1:7676/v1/run", {
            "session_id": session_id,
            "prompt": "stale writer should conflict",
            "expected_generation": 999999,
        }, headers=auth_headers)
        print(f"POST /v1/run (stale generation CAS) -> {s_cas} ({cas_ms:.1f} ms): {raw_cas}", flush=True)
        assert s_cas == 409, f"Expected 409 Conflict for stale generation, got {s_cas}: {raw_cas}"

        sse_headers = dict(auth_headers)
        sse_headers["Accept"] = "text/event-stream"
        s2, ct2, raw2, t2_ms = http_raw("POST", "http://127.0.0.1:7676/v1/run", {
            "session_id": session_id,
            "prompt": "TURN2: glob and read src/greeting.txt from prior turn",
            "model": "override-model",
        }, headers=sse_headers)
        events = parse_sse(raw2)
        event_names = [name for name, _ in events]
        done_payload = next((data for name, data in events if name == "done"), None)
        print(f"POST /v1/run (Turn 2 SSE, model override) -> {s2} ({t2_ms:.1f} ms) ct={ct2} events={event_names}", flush=True)
        print(f"  done payload: {json.dumps(done_payload)}", flush=True)
        assert s2 == 200, f"Turn 2 SSE failed: {raw2}"
        assert "text/event-stream" in ct2, f"Expected text/event-stream, got {ct2}"
        assert "turn_start" in event_names
        assert event_names.count("tool_start") == 3
        assert event_names.count("tool_result") == 3
        assert "text_delta" in event_names
        assert done_payload is not None
        assert done_payload["model"] == "override-model"
        assert done_payload["hydrated_files"] >= 2
        assert done_payload["history_turns"] == 2
        assert "model=override-model" in done_payload["reply"]
        assert "prior_history=True" in done_payload["reply"]
        assert "glob=[src/greeting.txt]" in done_payload["reply"]
        assert "grep=[src/greeting.txt:1: hello from turn 1 (persisted via Fastly KV)]" in done_payload["reply"]
        assert "content=[hello from turn 1 (persisted via Fastly KV)]" in done_payload["reply"]

        s_files_unauth, _, _, _ = http_raw("GET", f"http://127.0.0.1:7676/v1/sessions/{session_id}/files")
        assert s_files_unauth == 401

        s_files, _, raw_files, files_ms = http_raw(
            "GET",
            f"http://127.0.0.1:7676/v1/sessions/{session_id}/files",
            headers=auth_headers,
        )
        files_payload = json.loads(raw_files)
        print(f"GET /v1/sessions/{{id}}/files -> {s_files} ({files_ms:.1f} ms): keys={list(files_payload.get('files', {}).keys())}", flush=True)
        assert s_files == 200
        assert files_payload["files"]["src/greeting.txt"].strip() == "hello from turn 1 (persisted via Fastly KV)"
        assert files_payload["files"]["README.md"] == "# seed workspace\n"

        s_del_unauth, _, _, _ = http_raw("DELETE", f"http://127.0.0.1:7676/v1/sessions/{session_id}")
        assert s_del_unauth == 401

        s_del, _, raw_del, del_ms = http_raw(
            "DELETE",
            f"http://127.0.0.1:7676/v1/sessions/{session_id}",
            headers=auth_headers,
        )
        del_payload = json.loads(raw_del)
        print(f"DELETE /v1/sessions/{{id}} -> {s_del} ({del_ms:.1f} ms): {del_payload}", flush=True)
        assert s_del == 200
        assert del_payload["deleted"] >= 4

        s_after, _, raw_after, _ = http_raw(
            "GET",
            f"http://127.0.0.1:7676/v1/sessions/{session_id}/files",
            headers=auth_headers,
        )
        assert s_after == 200
        assert json.loads(raw_after)["files"] == {}

        s_retry, _, raw_retry, retry_ms = http_raw("POST", "http://127.0.0.1:7676/v1/run", {
            "session_id": f"{session_id}-retry",
            "prompt": "RETRY_TEST",
        }, headers=sse_headers)
        retry_events = parse_sse(raw_retry)
        retry_names = [n for n, _ in retry_events]
        print(f"POST /v1/run (429 retry SSE) -> {s_retry} ({retry_ms:.1f} ms) events={retry_names}", flush=True)
        assert s_retry == 200
        assert "llm_retry" in retry_names, f"Expected llm_retry SSE event: {retry_events}"
        retry_done = next(d for n, d in retry_events if n == "done")
        assert "Retry succeeded: manifest=True" in retry_done["reply"]

        s_cont, _, raw_cont, cont_ms = http_raw("POST", "http://127.0.0.1:7676/v1/run", {
            "session_id": f"{session_id}-cont",
            "prompt": "CONTINUE_TEST",
            "max_steps": 1,
        }, headers=auth_headers)
        cont_payload = json.loads(raw_cont)
        print(f"POST /v1/run (max_steps=1 continue) -> {s_cont} ({cont_ms:.1f} ms): status={cont_payload.get('status')}", flush=True)
        assert s_cont == 200
        assert cont_payload["status"] == "continue", f"Expected status=continue, got {cont_payload}"
        assert "step1.txt" in cont_payload["files_written"]

        print("ALL E2E CHECKS PASSED!", flush=True)
    finally:
        viceroy_proc.terminate()
        mock_proc.terminate()
        try:
            _, v_err = viceroy_proc.communicate(timeout=3)
            if v_err:
                sys.stderr.write(v_err.decode("utf-8", errors="replace"))
        except Exception:
            viceroy_proc.kill()
        try:
            mock_proc.communicate(timeout=3)
        except Exception:
            mock_proc.kill()


if __name__ == "__main__":
    main()
