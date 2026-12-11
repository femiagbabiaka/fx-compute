const std = @import("std");
const fx = @import("fx");
const fastly = @import("fastly.zig");
const config_mod = @import("config.zig");
const vfs_mod = @import("vfs.zig");
const journal_store = @import("journal_store.zig");
const fx_agent = @import("fx_agent.zig");

const Allocator = std.mem.Allocator;

pub const panic = fx.wasm_panic.panic;

const kv_store_name = "fx_store";

pub fn main(init: std.process.Init) !void {
    fx.io_mod.setIo(init.io);
    fx.io_mod.setEnvironMap(init.environ_map);
    const alloc = std.heap.c_allocator;

    try fastly.abiInit();
    const downstream = try fastly.http_req.getDownstream();

    var method_buf: [32]u8 = undefined;
    const method = try fastly.http_req.getMethod(downstream.req, &method_buf);
    var uri_buf: [2048]u8 = undefined;
    const uri = try fastly.http_req.getUri(downstream.req, &uri_buf);
    const path = extractPath(uri);

    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/v1/health")) {
        try sendJsonResponse(200, "{\"status\":\"ok\",\"engine\":\"fx-compute\"}");
        return;
    }

    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/v1/run")) {
        handleRun(alloc, downstream.req, downstream.body) catch |err| {
            try sendErrorResponse(alloc, err);
        };
        return;
    }

    if (parseSessionFilesPath(path)) |session_id| {
        if (std.mem.eql(u8, method, "GET")) {
            handleGetSessionFiles(alloc, downstream.req, session_id) catch |err| {
                try sendErrorResponse(alloc, err);
            };
            return;
        }
    }

    if (parseSessionPath(path)) |session_id| {
        if (std.mem.eql(u8, method, "DELETE")) {
            handleDeleteSession(alloc, downstream.req, session_id) catch |err| {
                try sendErrorResponse(alloc, err);
            };
            return;
        }
    }

    try sendJsonResponse(404, "{\"error\":\"not_found\"}");
}

fn sendErrorResponse(alloc: Allocator, err: anyerror) !void {
    const le = fastly.kv_store.last_error;
    const err_body = if (le.op.len > 0)
        std.fmt.allocPrint(alloc, "{{\"error\":\"{s}\",\"kv_op\":\"{s}\",\"fastly_status\":{d},\"kv_error\":{d}}}", .{ @errorName(err), le.op, le.status, le.kv_err }) catch "{\"error\":\"internal\"}"
    else
        std.fmt.allocPrint(alloc, "{{\"error\":\"{s}\"}}", .{@errorName(err)}) catch "{\"error\":\"internal\"}";
    defer alloc.free(err_body);
    try sendJsonResponse(500, err_body);
}

fn parseSessionFilesPath(path: []const u8) ?[]const u8 {
    const prefix = "/v1/sessions/";
    const suffix = "/files";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    if (!std.mem.endsWith(u8, path, suffix)) return null;
    if (path.len <= prefix.len + suffix.len) return null;
    const id = path[prefix.len .. path.len - suffix.len];
    if (std.mem.findScalar(u8, id, '/') != null) return null;
    return id;
}

fn parseSessionPath(path: []const u8) ?[]const u8 {
    const prefix = "/v1/sessions/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    if (path.len <= prefix.len) return null;
    const id = path[prefix.len..];
    if (std.mem.findScalar(u8, id, '/') != null) return null;
    return id;
}

fn handleGetSessionFiles(alloc: Allocator, req: fastly.RequestHandle, session_id: []const u8) !void {
    var svc_cfg = try config_mod.ServiceConfig.load(alloc);
    defer svc_cfg.deinit(alloc);

    if (!svc_cfg.isAuthorized(req)) {
        try sendJsonResponse(401, "{\"error\":\"unauthorized\"}");
        return;
    }

    const store = fastly.kv_store.openStore(kv_store_name) catch {
        try sendJsonResponse(503, "{\"error\":\"kv_store_unavailable\"}");
        return;
    };

    var vfs = vfs_mod.Vfs.init(alloc, store, session_id);
    defer vfs.deinit();
    try vfs.hydrateFromKv();

    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(alloc);
    var it = vfs.files.iterator();
    while (it.next()) |kv| {
        if (!kv.value_ptr.deleted) {
            try keys.append(alloc, kv.key_ptr.*);
        }
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"session_id\":");
    try std.json.Stringify.value(session_id, .{}, &out.writer);
    try out.writer.writeAll(",\"files\":{");
    for (keys.items, 0..) |k, idx| {
        if (idx > 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(k, .{}, &out.writer);
        try out.writer.writeByte(':');
        const entry = vfs.files.get(k).?;
        try std.json.Stringify.value(entry.content, .{}, &out.writer);
    }
    try out.writer.writeAll("}}");

    try sendJsonResponse(200, out.writer.buffered());
}

fn handleDeleteSession(alloc: Allocator, req: fastly.RequestHandle, session_id: []const u8) !void {
    var svc_cfg = try config_mod.ServiceConfig.load(alloc);
    defer svc_cfg.deinit(alloc);

    if (!svc_cfg.isAuthorized(req)) {
        try sendJsonResponse(401, "{\"error\":\"unauthorized\"}");
        return;
    }

    const store = fastly.kv_store.openStore(kv_store_name) catch {
        try sendJsonResponse(503, "{\"error\":\"kv_store_unavailable\"}");
        return;
    };

    const deleted = try vfs_mod.Vfs.deleteSessionKeys(alloc, store, session_id);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{
        .session_id = session_id,
        .deleted = deleted,
    }, .{}, &out.writer);

    try sendJsonResponse(200, out.writer.buffered());
}

fn extractPath(uri: []const u8) []const u8 {
    var rest = uri;
    if (std.mem.find(u8, rest, "://")) |idx| {
        rest = rest[idx + 3 ..];
        if (std.mem.findScalar(u8, rest, '/')) |slash| {
            rest = rest[slash..];
        } else {
            return "/";
        }
    }
    if (std.mem.findScalar(u8, rest, '?')) |q| {
        return rest[0..q];
    }
    return rest;
}

fn wantsEventStream(req: fastly.RequestHandle) bool {
    var accept_buf: [256]u8 = undefined;
    const accept = fastly.http_req.getHeaderValue(req, "accept", &accept_buf) orelse return false;
    return std.mem.find(u8, accept, "text/event-stream") != null;
}

fn beginSseStream() !fastly.BodyHandle {
    const resp = try fastly.http_resp.create();
    try fastly.http_resp.setStatus(resp, 200);
    try fastly.http_resp.appendHeader(resp, "content-type", "text/event-stream");
    try fastly.http_resp.appendHeader(resp, "cache-control", "no-cache");
    const body = try fastly.http_body.create();
    try fastly.http_resp.sendDownstream(resp, body, true);
    return body;
}

fn handleRun(alloc: Allocator, req: fastly.RequestHandle, body_handle: fastly.BodyHandle) !void {
    var svc_cfg = try config_mod.ServiceConfig.load(alloc);
    defer svc_cfg.deinit(alloc);

    if (!svc_cfg.isAuthorized(req)) {
        try sendJsonResponse(401, "{\"error\":\"unauthorized\"}");
        return;
    }

    const raw_body = try fastly.http_body.readAll(alloc, body_handle);
    defer alloc.free(raw_body);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw_body, .{}) catch {
        try sendJsonResponse(400, "{\"error\":\"invalid_json\"}");
        return;
    };
    if (parsed != .object) {
        try sendJsonResponse(400, "{\"error\":\"expected_json_object\"}");
        return;
    }

    const session_id_val = parsed.object.get("session_id") orelse {
        try sendJsonResponse(400, "{\"error\":\"missing_session_id\"}");
        return;
    };
    const prompt_val = parsed.object.get("prompt") orelse {
        try sendJsonResponse(400, "{\"error\":\"missing_prompt\"}");
        return;
    };
    if (session_id_val != .string or prompt_val != .string) {
        try sendJsonResponse(400, "{\"error\":\"invalid_field_types\"}");
        return;
    }

    const session_id = session_id_val.string;
    const prompt = prompt_val.string;

    var model: []const u8 = svc_cfg.llm_model;
    if (parsed.object.get("model")) |m_val| {
        if (m_val == .string and m_val.string.len > 0) {
            model = m_val.string;
        }
    }

    var system_prompt: ?[]const u8 = null;
    if (parsed.object.get("system_prompt")) |sp_val| {
        if (sp_val == .string and sp_val.string.len > 0) {
            system_prompt = sp_val.string;
        }
    }

    var max_tokens: u32 = 2560;
    if (parsed.object.get("max_tokens")) |mt_val| {
        if (mt_val == .integer and mt_val.integer > 0 and mt_val.integer <= 65536) {
            max_tokens = @intCast(mt_val.integer);
        }
    }

    var max_steps: usize = 8;
    if (parsed.object.get("max_steps")) |ms_val| {
        if (ms_val == .integer and ms_val.integer > 0 and ms_val.integer <= 64) {
            max_steps = @intCast(ms_val.integer);
        }
    }

    var max_duration_ms: u64 = 60_000;
    if (parsed.object.get("max_duration_ms")) |md_val| {
        if (md_val == .integer and md_val.integer > 0 and md_val.integer <= 115_000) {
            max_duration_ms = @intCast(md_val.integer);
        }
    }

    var stream_mode = wantsEventStream(req);
    if (parsed.object.get("stream")) |s_val| {
        if (s_val == .bool and s_val.bool) {
            stream_mode = true;
        }
    }

    var expected_generation_override: ?u64 = null;
    if (parsed.object.get("expected_generation")) |g_val| {
        if (g_val == .integer and g_val.integer >= 0) {
            expected_generation_override = @intCast(g_val.integer);
        } else if (g_val == .string and g_val.string.len > 0) {
            expected_generation_override = std.fmt.parseInt(u64, g_val.string, 10) catch null;
        }
    }

    const store_opt: ?fastly.KvStoreHandle = fastly.kv_store.openStore(kv_store_name) catch null;

    var vfs = vfs_mod.Vfs.init(alloc, store_opt, session_id);
    defer vfs.deinit();
    try vfs.hydrateFromKv();

    if (parsed.object.get("files")) |files_val| {
        if (files_val == .object) {
            var it = files_val.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == .string) {
                    try vfs.writeFile(kv.key_ptr.*, kv.value_ptr.*.string);
                }
            }
        }
    }

    var loaded: journal_store.LoadedSession = if (store_opt) |store|
        try journal_store.loadSession(alloc, store, session_id)
    else
        .{};
    defer loaded.deinit(alloc);

    var stream_body: ?fastly.BodyHandle = null;
    if (stream_mode) {
        stream_body = try beginSseStream();
        fx_agent.emitSse(alloc, stream_body, "turn_start", .{
            .session_id = session_id,
            .model = model,
            .hydrated_files = vfs.hydrated_count,
            .prior_turns = loaded.history.len,
        });
    }
    defer if (stream_body) |sb| fastly.http_body.closeHandle(sb);

    var turn_out = fx_agent.runTurn(alloc, &vfs, &loaded, prompt, .{
        .backend_name = svc_cfg.llm_backend,
        .base_url = svc_cfg.llm_base_url,
        .model = model,
        .system_prompt = system_prompt,
        .max_tokens = max_tokens,
        .max_steps = max_steps,
        .max_duration_ms = max_duration_ms,
        .stream_body = stream_body,
    }) catch |err| {
        if (stream_body != null) {
            fx_agent.emitSse(alloc, stream_body, "error", .{ .@"error" = @errorName(err), .status = @as(u16, 500) });
            return;
        }
        return err;
    };
    defer turn_out.deinit(alloc);

    const save_report: journal_store.SaveReport = if (store_opt) |store|
        journal_store.saveSession(
            alloc,
            store,
            session_id,
            &loaded,
            expected_generation_override,
            turn_out.full_history,
            turn_out.usage,
            model,
        ) catch |err| {
            if (err == error.JournalConflict) {
                if (stream_body != null) {
                    fx_agent.emitSse(alloc, stream_body, "error", .{ .@"error" = "session_conflict", .status = @as(u16, 409) });
                    return;
                }
                try sendJsonResponse(409, "{\"error\":\"session_conflict\"}");
                return;
            }
            return err;
        }
    else
        .{
            .journal_events = loaded.events_json_items.items.len,
            .checkpoint_bytes = 0,
            .history_turns = turn_out.full_history.len,
            .generation = null,
        };

    const files_written = try vfs.flushDirtyToKv();
    defer alloc.free(files_written);

    var gen_str_buf: [32]u8 = undefined;
    const gen_str: ?[]const u8 = if (save_report.generation) |g|
        std.fmt.bufPrint(&gen_str_buf, "{d}", .{g}) catch null
    else
        null;

    const ResponsePayload = struct {
        status: []const u8,
        session_id: []const u8,
        model: []const u8,
        kv_enabled: bool,
        reply: []const u8,
        tool_calls: usize,
        hydrated_files: usize,
        files_written: []const []const u8,
        history_turns: usize,
        journal_events: usize,
        checkpoint_bytes: usize,
        journal_generation: ?u64,
        journal_generation_str: ?[]const u8,
        http_error: ?[]const u8,
    };

    const payload = ResponsePayload{
        .status = turn_out.status,
        .session_id = session_id,
        .model = model,
        .kv_enabled = store_opt != null,
        .reply = turn_out.reply,
        .tool_calls = turn_out.tool_calls,
        .hydrated_files = vfs.hydrated_count,
        .files_written = files_written,
        .history_turns = save_report.history_turns,
        .journal_events = save_report.journal_events,
        .checkpoint_bytes = save_report.checkpoint_bytes,
        .journal_generation = save_report.generation,
        .journal_generation_str = gen_str,
        .http_error = turn_out.http_error,
    };

    if (stream_body != null) {
        fx_agent.emitSse(alloc, stream_body, "done", payload);
        return;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(payload, .{}, &out.writer);

    try sendJsonResponse(200, out.writer.buffered());
}

fn sendJsonResponse(status: u16, json_body: []const u8) !void {
    const resp = try fastly.http_resp.create();
    try fastly.http_resp.setStatus(resp, status);
    try fastly.http_resp.appendHeader(resp, "content-type", "application/json");
    const body = try fastly.http_body.create();
    try fastly.http_body.writeAll(body, json_body);
    try fastly.http_resp.sendDownstream(resp, body, false);
}
