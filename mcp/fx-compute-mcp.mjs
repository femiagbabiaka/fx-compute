#!/usr/bin/env node
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";

const PROTOCOL_VERSION = "2024-11-05";
const SERVER_INFO = { name: "fx-compute-mcp", version: "0.1.0" };
const MAX_PACK_BYTES = 2 * 1024 * 1024;
const SKIP_DIRS = new Set([".git", "node_modules", ".zig-cache", "zig-out", "dist", "build", "pkg"]);

function getServiceUrl() {
  const url = (process.env.FX_COMPUTE_URL || "").trim().replace(/\/+$/, "");
  if (!url) {
    throw new Error("FX_COMPUTE_URL environment variable is required");
  }
  return url;
}

function getCallerToken() {
  if (process.env.FX_COMPUTE_TOKEN && process.env.FX_COMPUTE_TOKEN.trim()) {
    return process.env.FX_COMPUTE_TOKEN.trim();
  }
  const tokenPath = path.join(os.homedir(), ".config", "fx-compute", "caller_token");
  if (fs.existsSync(tokenPath)) {
    return fs.readFileSync(tokenPath, "utf8").trim();
  }
  return "";
}

function authHeaders(extra = {}) {
  const headers = { ...extra };
  const token = getCallerToken();
  if (token) {
    headers.Authorization = `Bearer ${token}`;
  }
  return headers;
}

function resolveInsideCwd(cwd, relPath) {
  if (typeof relPath !== "string" || relPath.length === 0) {
    throw new Error("Empty path is not allowed");
  }
  if (path.isAbsolute(relPath)) {
    throw new Error(`Absolute path not allowed: ${relPath}`);
  }
  const root = path.resolve(cwd);
  const resolved = path.resolve(root, relPath);
  const rel = path.relative(root, resolved);
  if (rel.startsWith("..") || path.isAbsolute(rel)) {
    throw new Error(`Path escapes workspace root: ${relPath}`);
  }
  return { root, resolved, rel: rel.split(path.sep).join("/") };
}

function packPaths(cwd, pathsList) {
  const packed = {};
  let totalBytes = 0;

  function addFile(root, fullPath) {
    const stat = fs.statSync(fullPath);
    if (!stat.isFile()) return;
    const rel = path.relative(root, fullPath).split(path.sep).join("/");
    if (rel.startsWith("..") || path.isAbsolute(rel)) {
      throw new Error(`Path escapes workspace root: ${rel}`);
    }
    const buf = fs.readFileSync(fullPath);
    if (buf.includes(0)) return;
    if (totalBytes + buf.length > MAX_PACK_BYTES) {
      throw new Error(`Packed files exceed ${MAX_PACK_BYTES} byte limit`);
    }
    packed[rel] = buf.toString("utf8");
    totalBytes += buf.length;
  }

  function walk(root, fullPath) {
    const stat = fs.statSync(fullPath);
    if (stat.isFile()) {
      addFile(root, fullPath);
      return;
    }
    if (stat.isDirectory()) {
      for (const entry of fs.readdirSync(fullPath, { withFileTypes: true })) {
        if (entry.isDirectory() && SKIP_DIRS.has(entry.name)) continue;
        walk(root, path.join(fullPath, entry.name));
      }
    }
  }

  for (const p of pathsList) {
    const { root, resolved } = resolveInsideCwd(cwd, p);
    if (!fs.existsSync(resolved)) {
      throw new Error(`Path not found: ${p}`);
    }
    walk(root, resolved);
  }
  return packed;
}

function parseSseText(raw) {
  const events = [];
  let currentEvent = null;
  for (const line of raw.split(/\r?\n/)) {
    if (line.startsWith("event: ")) {
      currentEvent = line.slice(7).trim();
    } else if (line.startsWith("data: ")) {
      events.push({ event: currentEvent || "message", data: JSON.parse(line.slice(6)) });
      currentEvent = null;
    }
  }
  return events;
}

function unifiedDiff(filePath, oldText, newText) {
  if (oldText === newText) return "";
  const oldLines = oldText === null ? [] : oldText.split("\n");
  const newLines = newText.split("\n");
  const header = [
    `--- ${oldText === null ? "/dev/null" : `a/${filePath}`}`,
    `+++ b/${filePath}`,
    `@@ -${oldText === null ? 0 : 1},${oldLines.length} +1,${newLines.length} @@`,
  ];
  const body = [];
  const maxLen = Math.max(oldLines.length, newLines.length);
  for (let i = 0; i < maxLen; i += 1) {
    const a = i < oldLines.length ? oldLines[i] : undefined;
    const b = i < newLines.length ? newLines[i] : undefined;
    if (a === b) {
      body.push(` ${a}`);
    } else {
      if (a !== undefined) body.push(`-${a}`);
      if (b !== undefined) body.push(`+${b}`);
    }
  }
  return [...header, ...body].join("\n");
}

async function fetchSessionFiles(sessionId) {
  const url = `${getServiceUrl()}/v1/sessions/${encodeURIComponent(sessionId)}/files`;
  const resp = await fetch(url, { method: "GET", headers: authHeaders() });
  const text = await resp.text();
  if (!resp.ok) {
    throw new Error(`GET /v1/sessions/${sessionId}/files failed (${resp.status}): ${text}`);
  }
  return JSON.parse(text);
}

async function runSingleTurn(body) {
  const resp = await fetch(`${getServiceUrl()}/v1/run`, {
    method: "POST",
    headers: authHeaders({
      "Content-Type": "application/json",
      Accept: "text/event-stream",
    }),
    body: JSON.stringify(body),
  });

  const raw = await resp.text();
  if (!resp.ok) {
    throw new Error(`POST /v1/run failed (${resp.status}): ${raw}`);
  }

  const ct = resp.headers.get("content-type") || "";
  let donePayload = null;
  let retries = 0;
  if (ct.includes("text/event-stream")) {
    const events = parseSseText(raw);
    retries = events.filter((e) => e.event === "llm_retry").length;
    const errEv = events.find((e) => e.event === "error");
    if (errEv) {
      throw new Error(`Stream error: ${JSON.stringify(errEv.data)}`);
    }
    const doneEv = events.find((e) => e.event === "done");
    if (!doneEv) {
      throw new Error("SSE stream ended without done event");
    }
    donePayload = doneEv.data;
  } else {
    donePayload = JSON.parse(raw);
  }
  return { donePayload, retries };
}

async function handleFxRun(args) {
  const prompt = args.prompt;
  if (typeof prompt !== "string" || prompt.length === 0) {
    throw new Error("prompt is required");
  }
  const cwd = args.cwd ? path.resolve(args.cwd) : process.cwd();
  const sessionId =
    typeof args.session_id === "string" && args.session_id.length > 0
      ? args.session_id
      : `ses_${crypto.randomBytes(8).toString("hex")}`;

  const files = {};
  if (Array.isArray(args.paths) && args.paths.length > 0) {
    Object.assign(files, packPaths(cwd, args.paths));
  }
  if (args.files && typeof args.files === "object") {
    for (const [k, v] of Object.entries(args.files)) {
      const { rel } = resolveInsideCwd(cwd, k);
      if (typeof v === "string") {
        files[rel] = v;
      }
    }
  }

  const maxContinuations =
    typeof args.max_continuations === "number" && args.max_continuations >= 0
      ? Math.min(Math.floor(args.max_continuations), 10)
      : 4;

  const baseOpts = {};
  if (typeof args.model === "string" && args.model.length > 0) baseOpts.model = args.model;
  if (typeof args.system_prompt === "string" && args.system_prompt.length > 0) {
    baseOpts.system_prompt = args.system_prompt;
  }
  if (typeof args.max_tokens === "number" && args.max_tokens > 0) {
    baseOpts.max_tokens = Math.floor(args.max_tokens);
  }
  if (typeof args.max_steps === "number" && args.max_steps > 0) {
    baseOpts.max_steps = Math.floor(args.max_steps);
  }
  if (typeof args.max_duration_ms === "number" && args.max_duration_ms > 0) {
    baseOpts.max_duration_ms = Math.floor(args.max_duration_ms);
  }

  let body = { session_id: sessionId, prompt, ...baseOpts };
  if (Object.keys(files).length > 0) body.files = files;

  let totalToolCalls = 0;
  let totalRetries = 0;
  let continuations = 0;
  const writtenSet = new Set();
  const replyParts = [];
  let lastPayload = null;

  while (true) {
    const { donePayload, retries } = await runSingleTurn(body);
    lastPayload = donePayload;
    totalToolCalls += donePayload.tool_calls || 0;
    totalRetries += retries;
    for (const f of donePayload.files_written || []) writtenSet.add(f);
    if (donePayload.reply) replyParts.push(donePayload.reply);

    if (donePayload.status !== "continue" || continuations >= maxContinuations) {
      break;
    }
    continuations += 1;
    body = {
      session_id: sessionId,
      prompt: "Continue from where you left off.",
      ...baseOpts,
    };
    if (donePayload.journal_generation_str) {
      body.expected_generation = donePayload.journal_generation_str;
    } else if (donePayload.journal_generation !== null && donePayload.journal_generation !== undefined) {
      body.expected_generation = String(donePayload.journal_generation);
    }
  }

  return {
    status: lastPayload.status || "completed",
    session_id: lastPayload.session_id,
    model: lastPayload.model,
    reply: replyParts.join("\n"),
    files_written: Array.from(writtenSet),
    tool_calls: totalToolCalls,
    continuations,
    retries: totalRetries,
    history_turns: lastPayload.history_turns || 0,
    journal_generation: lastPayload.journal_generation ?? null,
    http_error: lastPayload.http_error ?? null,
  };
}

async function handleFxDiff(args) {
  if (typeof args.session_id !== "string" || args.session_id.length === 0) {
    throw new Error("session_id is required");
  }
  const cwd = args.cwd ? path.resolve(args.cwd) : process.cwd();
  const data = await fetchSessionFiles(args.session_id);
  const remoteFiles = data.files || {};

  const created = [];
  const modified = [];
  const unchanged = [];
  const diffs = [];

  for (const relPath of Object.keys(remoteFiles).sort()) {
    const { resolved, rel } = resolveInsideCwd(cwd, relPath);
    const remoteContent = remoteFiles[relPath];
    if (!fs.existsSync(resolved)) {
      created.push(rel);
      diffs.push(unifiedDiff(rel, null, remoteContent));
    } else {
      const localContent = fs.readFileSync(resolved, "utf8");
      if (localContent === remoteContent) {
        unchanged.push(rel);
      } else {
        modified.push(rel);
        diffs.push(unifiedDiff(rel, localContent, remoteContent));
      }
    }
  }

  return {
    session_id: args.session_id,
    created,
    modified,
    unchanged,
    diff: diffs.filter(Boolean).join("\n"),
  };
}

async function handleFxApply(args) {
  if (typeof args.session_id !== "string" || args.session_id.length === 0) {
    throw new Error("session_id is required");
  }
  const cwd = args.cwd ? path.resolve(args.cwd) : process.cwd();
  const data = await fetchSessionFiles(args.session_id);
  const remoteFiles = data.files || {};
  const filterSet =
    Array.isArray(args.paths) && args.paths.length > 0
      ? new Set(args.paths.map((p) => resolveInsideCwd(cwd, p).rel))
      : null;

  const applied = [];
  for (const relPath of Object.keys(remoteFiles).sort()) {
    const { resolved, rel } = resolveInsideCwd(cwd, relPath);
    if (filterSet && !filterSet.has(rel)) continue;
    fs.mkdirSync(path.dirname(resolved), { recursive: true });
    fs.writeFileSync(resolved, remoteFiles[relPath], "utf8");
    applied.push(rel);
  }

  return { session_id: args.session_id, applied };
}

async function handleFxDelete(args) {
  if (typeof args.session_id !== "string" || args.session_id.length === 0) {
    throw new Error("session_id is required");
  }
  const url = `${getServiceUrl()}/v1/sessions/${encodeURIComponent(args.session_id)}`;
  const resp = await fetch(url, { method: "DELETE", headers: authHeaders() });
  const text = await resp.text();
  if (!resp.ok) {
    throw new Error(`DELETE /v1/sessions/${args.session_id} failed (${resp.status}): ${text}`);
  }
  return JSON.parse(text);
}

const TOOLS = [
  {
    name: "fx_run",
    description: "Run an fx coding agent turn on Fastly Compute with optional local workspace files.",
    inputSchema: {
      type: "object",
      properties: {
        prompt: { type: "string" },
        paths: { type: "array", items: { type: "string" } },
        files: { type: "object", additionalProperties: { type: "string" } },
        session_id: { type: "string" },
        model: { type: "string" },
        system_prompt: { type: "string" },
        max_tokens: { type: "integer" },
        max_steps: { type: "integer" },
        max_duration_ms: { type: "integer" },
        max_continuations: { type: "integer" },
        cwd: { type: "string" },
      },
      required: ["prompt"],
    },
  },
  {
    name: "fx_diff",
    description: "Fetch remote session files from Fastly KV Store and diff them against a local workspace.",
    inputSchema: {
      type: "object",
      properties: {
        session_id: { type: "string" },
        cwd: { type: "string" },
      },
      required: ["session_id"],
    },
  },
  {
    name: "fx_apply",
    description: "Apply files from a Fastly Compute session back into the local workspace.",
    inputSchema: {
      type: "object",
      properties: {
        session_id: { type: "string" },
        paths: { type: "array", items: { type: "string" } },
        cwd: { type: "string" },
      },
      required: ["session_id"],
    },
  },
  {
    name: "fx_delete",
    description: "Delete all Fastly KV Store state (files, journal, checkpoint) for a session.",
    inputSchema: {
      type: "object",
      properties: {
        session_id: { type: "string" },
      },
      required: ["session_id"],
    },
  },
];

function send(msg) {
  process.stdout.write(`${JSON.stringify(msg)}\n`);
}

async function handleRequest(req) {
  const { id, method, params } = req;
  if (method === "notifications/initialized") return;

  if (method === "initialize") {
    send({
      jsonrpc: "2.0",
      id,
      result: {
        protocolVersion: PROTOCOL_VERSION,
        capabilities: { tools: {} },
        serverInfo: SERVER_INFO,
      },
    });
    return;
  }

  if (method === "ping") {
    send({ jsonrpc: "2.0", id, result: {} });
    return;
  }

  if (method === "tools/list") {
    send({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
    return;
  }

  if (method === "tools/call") {
    const toolName = params?.name;
    const args = params?.arguments || {};
    try {
      let result;
      if (toolName === "fx_run") result = await handleFxRun(args);
      else if (toolName === "fx_diff") result = await handleFxDiff(args);
      else if (toolName === "fx_apply") result = await handleFxApply(args);
      else if (toolName === "fx_delete") result = await handleFxDelete(args);
      else throw new Error(`Unknown tool: ${toolName}`);

      send({
        jsonrpc: "2.0",
        id,
        result: {
          content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
          structuredContent: result,
        },
      });
    } catch (err) {
      send({
        jsonrpc: "2.0",
        id,
        result: {
          isError: true,
          content: [{ type: "text", text: String(err?.message || err) }],
        },
      });
    }
    return;
  }

  if (id !== undefined) {
    send({
      jsonrpc: "2.0",
      id,
      error: { code: -32601, message: `Method not found: ${method}` },
    });
  }
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let req;
  try {
    req = JSON.parse(trimmed);
  } catch (err) {
    send({ jsonrpc: "2.0", id: null, error: { code: -32700, message: String(err) } });
    return;
  }
  handleRequest(req).catch((err) => {
    if (req.id !== undefined) {
      send({ jsonrpc: "2.0", id: req.id, error: { code: -32603, message: String(err) } });
    }
  });
});
