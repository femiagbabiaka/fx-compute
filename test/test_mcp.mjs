import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";

async function waitForHealth(url, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const r = await fetch(`${url}/v1/health`);
      if (r.ok) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error(`Timed out waiting for ${url}/v1/health`);
}

function createMcpClient(env) {
  const proc = spawn(process.execPath, ["mcp/fx-compute-mcp.mjs"], {
    env: { ...process.env, ...env },
    stdio: ["pipe", "pipe", "pipe"],
  });
  const pending = new Map();
  let nextId = 1;
  const rl = readline.createInterface({ input: proc.stdout });
  rl.on("line", (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    const cb = pending.get(msg.id);
    if (cb) {
      pending.delete(msg.id);
      cb(msg);
    }
  });

  function call(method, params) {
    const id = nextId++;
    return new Promise((resolve, reject) => {
      pending.set(id, (msg) => {
        if (msg.error) reject(new Error(JSON.stringify(msg.error)));
        else resolve(msg.result);
      });
      proc.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  }

  function close() {
    proc.kill();
  }

  return { call, close };
}

async function main() {
  const wasmPath = path.resolve("zig-out/bin/fx-compute.wasm");
  assert(fs.existsSync(wasmPath), `Missing ${wasmPath}`);

  const mockProc = spawn("python3", ["test/mock_llm.py", "18080"], { stdio: "ignore" });
  const viceroyProc = spawn(
    "viceroy",
    ["-C", "fastly.toml", "--addr", "127.0.0.1:7677", wasmPath],
    { stdio: "ignore" },
  );

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "fx-mcp-test-"));
  fs.writeFileSync(path.join(tmpDir, "README.md"), "# local seed\n", "utf8");

  let mcp;
  try {
    const baseUrl = "http://127.0.0.1:7677";
    await waitForHealth(baseUrl);

    mcp = createMcpClient({
      FX_COMPUTE_URL: baseUrl,
      FX_COMPUTE_TOKEN: "local-caller-secret",
    });

    const initRes = await mcp.call("initialize", {
      protocolVersion: "2024-11-05",
      capabilities: {},
      clientInfo: { name: "test-client", version: "0.1.0" },
    });
    assert.equal(initRes.protocolVersion, "2024-11-05");
    assert.equal(initRes.serverInfo.name, "fx-compute-mcp");

    const listRes = await mcp.call("tools/list", {});
    const toolNames = listRes.tools.map((t) => t.name).sort();
    assert.deepEqual(toolNames, ["fx_apply", "fx_delete", "fx_diff", "fx_run"]);

    const runRes = await mcp.call("tools/call", {
      name: "fx_run",
      arguments: {
        prompt: "TURN1: create and edit src/greeting.txt",
        paths: ["README.md"],
        cwd: tmpDir,
      },
    });
    assert(!runRes.isError, `fx_run failed: ${JSON.stringify(runRes)}`);
    const runData = JSON.parse(runRes.content[0].text);
    assert(runData.session_id.startsWith("ses_"));
    assert(runData.files_written.includes("src/greeting.txt"));
    console.log("MCP fx_run OK:", runData.session_id, "files_written=", runData.files_written);

    const diffRes = await mcp.call("tools/call", {
      name: "fx_diff",
      arguments: { session_id: runData.session_id, cwd: tmpDir },
    });
    assert(!diffRes.isError, `fx_diff failed: ${JSON.stringify(diffRes)}`);
    const diffData = JSON.parse(diffRes.content[0].text);
    assert.deepEqual(diffData.created, ["src/greeting.txt"]);
    assert(diffData.diff.includes("persisted via Fastly KV"));
    console.log("MCP fx_diff OK: created=", diffData.created);

    const applyRes = await mcp.call("tools/call", {
      name: "fx_apply",
      arguments: { session_id: runData.session_id, cwd: tmpDir },
    });
    assert(!applyRes.isError, `fx_apply failed: ${JSON.stringify(applyRes)}`);
    const appliedContent = fs.readFileSync(path.join(tmpDir, "src/greeting.txt"), "utf8");
    assert.equal(appliedContent.trim(), "hello from turn 1 (persisted via Fastly KV)");
    console.log("MCP fx_apply OK: wrote src/greeting.txt");

    const delRes = await mcp.call("tools/call", {
      name: "fx_delete",
      arguments: { session_id: runData.session_id },
    });
    assert(!delRes.isError, `fx_delete failed: ${JSON.stringify(delRes)}`);
    const delData = JSON.parse(delRes.content[0].text);
    assert(delData.deleted >= 3);
    console.log("MCP fx_delete OK: deleted=", delData.deleted);

    const contRes = await mcp.call("tools/call", {
      name: "fx_run",
      arguments: {
        prompt: "CONTINUE_TEST",
        max_steps: 1,
        max_continuations: 3,
        cwd: tmpDir,
      },
    });
    assert(!contRes.isError, `fx_run continuation failed: ${JSON.stringify(contRes)}`);
    const contData = JSON.parse(contRes.content[0].text);
    assert.equal(contData.status, "completed");
    assert.equal(contData.continuations, 1);
    assert(contData.files_written.includes("step1.txt"));
    assert(contData.reply.includes("Continued and finished!"));
    console.log("MCP auto-continuation OK: continuations=", contData.continuations);

    console.log("ALL MCP STDIO TESTS PASSED!");
  } finally {
    if (mcp) mcp.close();
    viceroyProc.kill();
    mockProc.kill();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
