# fx-compute

Run [`vercel-labs/fx`](https://github.com/vercel-labs/fx) (Zig coding agent) directly on **Fastly Compute (`wasm32-wasi`)** with zero JSPI, a **Fastly KV Store-backed in-memory VFS**, durable `libfx` journal & `FXCP` checkpoints with optimistic concurrency (`if_generation_match`), downstream SSE streaming, and a zero-dependency **MCP stdio bridge** (`mcp/fx-compute-mcp.mjs`).

## Architecture

- **`src/fastly.zig`** — Synchronous Fastly Compute WASI ABI bindings (`fastly_abi`, `fastly_http_req`, `fastly_http_resp`, `fastly_http_body`, `fastly_kv_store`, `fastly_secret_store`, `fastly_config_store`).
- **`src/http_transport.zig`** — Implements `fx`'s `host_stream_provider.Transport` over `fastly_http_req.send` + `fastly_http_body.read`, attaching LLM API credentials from Fastly Secret Store (`llm_secrets/api_key`).
- **`src/vfs.zig`** — In-memory VFS (`read`, `write`, `edit`, `glob`, `grep`) hydrated from and flushed to Fastly KV Store (`fx_store`) using URL-safe base64 keys (`ws-<sid>-f-<path>`).
- **`src/journal_store.zig`** — Persists and folds `fx`'s `libfx` journal (`ws-<sid>-journal`) with `if_generation_match` optimistic concurrency (`409 Conflict` on race) alongside binary `FXCP` checkpoints (`ws-<sid>-checkpoint`).
- **`src/fx_agent.zig`** — Wires `fx`'s `runtime_orchestrator.processAgentPrompt`, `host_chat_completions`, and VFS tools directly into the Compute binary.
- **`src/config.zig`** — Loads runtime configuration from Fastly Config Store (`fx_config`: `llm_backend`, `llm_base_url`, `llm_model`) and bearer auth from Secret Store (`fx_secrets/caller_token`).
- **`src/main.zig`** — HTTP router exposing:
  - `GET /v1/health`
  - `POST /v1/run` (JSON or `Accept: text/event-stream` SSE)
  - `GET /v1/sessions/{id}/files`
  - `DELETE /v1/sessions/{id}`
- **`mcp/fx-compute-mcp.mjs`** — Zero-dependency Node.js ESM stdio MCP server (`2024-11-05`) exposing `fx_run`, `fx_diff`, `fx_apply`, and `fx_delete`.

## Prerequisites

- Zig `0.17.1` (matches `vendor/fx/build.zig.zon`)
- `viceroy` (for local testing)
- `fastly` CLI (for packaging and deploying)
- Node.js 20+ (for the MCP bridge and MCP tests)

Clone with submodules:

```bash
git clone --recursive https://github.com/femiagbabiaka/fx-compute.git
```

## Build & Local Verification (`viceroy`)

```bash
zig build -Doptimize=ReleaseSmall
```

Build the Fastly Compute deployment archive (`pkg/fx-compute.tar.gz`):

```bash
fastly compute build --non-interactive
```

Run the end-to-end `viceroy` test suite (Config Store, bearer auth, JSON + SSE streaming, KV Store VFS persistence, `grep`, `if_generation_match` 409 CAS, session file sync, and deletion):

```bash
python3 test/e2e.py
```

Run the stdio MCP bridge test suite:

```bash
node test/test_mcp.mjs
```

## Deploying to Fastly Compute

Provision and link the following resources on your Fastly Compute service:

1. **Backend `llm`**: Point at your OpenAI-compatible LLM host (port `443`, TLS enabled, SNI/cert/override host set, 60s timeouts).
2. **Config Store `fx_config`**:
   - `llm_backend`: `"llm"`
   - `llm_base_url`: `"https://<your-llm-host>/v1/"`
   - `llm_model`: `"<default-model>"`
3. **KV Store `fx_store`**: Linked as `fx_store`.
4. **Secret Store `llm_secrets`**: Key `api_key` containing your LLM API key.
5. **Secret Store `fx_secrets`**: Key `caller_token` containing a random bearer token (`openssl rand -hex 24`).

Deploy:

```bash
fastly compute deploy --package pkg/fx-compute.tar.gz --service-id <YOUR_SERVICE_ID> --non-interactive
```

## MCP Client Configuration

Save your caller token to `~/.config/fx-compute/caller_token` (`chmod 600`) or pass `FX_COMPUTE_TOKEN`, and configure your MCP client:

```json
{
  "mcpServers": {
    "fx-compute": {
      "command": "node",
      "args": ["/path/to/fx-compute/mcp/fx-compute-mcp.mjs"],
      "env": {
        "FX_COMPUTE_URL": "https://<your-service>.edgecompute.app"
      }
    }
  }
}
```
