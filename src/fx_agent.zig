const std = @import("std");
const fx = @import("fx");
const fastly = @import("fastly.zig");
const vfs_mod = @import("vfs.zig");
const http_transport = @import("http_transport.zig");
const journal_store = @import("journal_store.zig");

const Allocator = std.mem.Allocator;

const tool_specs = [_]struct {
    name: []const u8,
    description: []const u8,
    schema_json: []const u8,
}{
    .{
        .name = "read",
        .description = "Read a file from the virtual workspace.",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
    },
    .{
        .name = "write",
        .description = "Write content to a file in the virtual workspace.",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}",
    },
    .{
        .name = "edit",
        .description = "Replace old_text with new_text in a workspace file.",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old_text\":{\"type\":\"string\"},\"new_text\":{\"type\":\"string\"}},\"required\":[\"path\",\"old_text\",\"new_text\"]}",
    },
    .{
        .name = "glob",
        .description = "List workspace files matching a glob pattern.",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}",
    },
    .{
        .name = "grep",
        .description = "Search workspace files for a text pattern, returning path:line: content matches.",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"glob\":{\"type\":\"string\"},\"case_insensitive\":{\"type\":\"boolean\"},\"max_matches\":{\"type\":\"integer\"}},\"required\":[\"pattern\"]}",
    },
};

pub const RunOptions = struct {
    backend_name: []const u8,
    base_url: []const u8,
    model: []const u8,
    system_prompt: ?[]const u8 = null,
    max_tokens: u32 = 2560,
    max_steps: usize = 8,
    max_duration_ms: u64 = 60_000,
    stream_body: ?fastly.BodyHandle = null,
};

pub const TurnOutput = struct {
    status: []const u8,
    reply: []u8,
    tool_calls: usize,
    new_turns: []fx.types.HistoryTurn,
    full_history: []fx.types.HistoryTurn,
    usage: fx.types.Usage,
    http_error: ?[]u8,

    pub fn deinit(self: *TurnOutput, alloc: Allocator) void {
        alloc.free(self.reply);
        fx.types.freeHistoryTurnSlice(alloc, self.new_turns);
        fx.types.freeHistoryTurnSlice(alloc, self.full_history);
        if (self.http_error) |e| alloc.free(e);
    }
};

const step_limit_sentinel = "FX_COMPUTE_STEP_LIMIT_REACHED";

const default_base_system_prompt =
    "You are fx running on Fastly Compute. Use workspace file tools to complete the task.\n" ++
    "Be concise and bullet-first. Write directly to the target file without unnecessary exploration or re-reading.";

pub fn emitSse(alloc: Allocator, body_opt: ?fastly.BodyHandle, event_name: []const u8, payload: anytype) void {
    const body = body_opt orelse return;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    out.writer.print("event: {s}\ndata: ", .{event_name}) catch return;
    std.json.Stringify.value(payload, .{}, &out.writer) catch return;
    out.writer.writeAll("\n\n") catch return;
    fastly.http_body.writeAll(body, out.writer.buffered()) catch {};
}

const RuntimeHost = struct {
    alloc: Allocator,
    vfs: *vfs_mod.Vfs,
    session: *journal_store.LoadedSession,
    model: []const u8,
    stream_body: ?fastly.BodyHandle = null,
    started_at: std.Io.Clock.Timestamp,
    max_duration_ms: u64,
    yield_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    needs_continue: bool = false,
    reply_buf: std.ArrayList(u8) = .empty,
    new_turns: std.ArrayList(fx.types.HistoryTurn) = .empty,
    tool_calls: usize = 0,
    usage: fx.types.Usage = .{},
    http_error: ?[]u8 = null,

    fn checkTimeBudget(self: *RuntimeHost) void {
        const now = std.Io.Clock.Timestamp.now(fx.io_mod.getIo(), .awake);
        const elapsed_ns = self.started_at.durationTo(now).raw.nanoseconds;
        if (elapsed_ns >= 0) {
            const elapsed_ms: u64 = @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms));
            if (elapsed_ms >= self.max_duration_ms) {
                self.yield_flag.store(true, .seq_cst);
                self.needs_continue = true;
            }
        }
    }

    fn deinit(self: *RuntimeHost) void {
        self.reply_buf.deinit(self.alloc);
        fx.types.freeHistoryTurnSlice(self.alloc, self.new_turns.items);
        self.new_turns.deinit(self.alloc);
        if (self.http_error) |e| self.alloc.free(e);
    }

    fn appendRuntimeContext(_: *anyopaque, _: Allocator, _: []const u8, _: *std.ArrayList(fx.types.ChatMessage)) anyerror!void {}

    fn checkToolAvailability(_: *anyopaque, _: Allocator, _: fx.types.ToolCall) anyerror!?[]const u8 {
        return null;
    }

    fn requestToolPermission(
        _: *anyopaque,
        _: Allocator,
        _: fx.types.ToolCall,
        _: fx.auto_classifier.ReviewTurnContext,
        _: fx.types.PermissionMode,
        _: []const fx.types.PermissionGrant,
        _: ?fx.runtime_tool_contracts.LiveToolAuthority,
        _: ?fx.runtime_tool_contracts.LivePermissionRevalidation,
        _: []const []const u8,
        _: ?[]const u8,
    ) anyerror!fx.command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }

    fn resolveDisplayTarget(_: *anyopaque, arena: Allocator, call: fx.types.ToolCall) anyerror!?[]const u8 {
        return try arena.dupe(u8, call.name);
    }

    fn describeAction(_: *anyopaque, arena: Allocator, call: fx.types.ToolCall, _: ?[]const u8, _: []const []const u8) anyerror![]const u8 {
        return arena.dupe(u8, call.name);
    }

    fn describeCompleted(_: *anyopaque, arena: Allocator, call: fx.types.ToolCall, _: ?[]const u8, _: []const []const u8) anyerror![]const u8 {
        return arena.dupe(u8, call.name);
    }

    fn describeDenied(_: *anyopaque, arena: Allocator, call: fx.types.ToolCall, _: ?[]const u8, _: []const u8, _: []const []const u8) anyerror![]const u8 {
        return arena.dupe(u8, call.name);
    }

    fn permissionTarget(_: *anyopaque, arena: Allocator, call: fx.types.ToolCall, _: []const []const u8) anyerror![]const u8 {
        return arena.dupe(u8, call.name);
    }

    fn setRecoveryCheckpoint(raw: *anyopaque, checkpoint: fx.session_codec.RecoveryCheckpoint) anyerror!void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        try self.session.appendEvent(self.alloc, .{
            .turn_progress = .{
                .checkpoint = checkpoint,
                .model = self.model,
            },
        });
    }

    fn clearRecoveryCheckpoint(_: *anyopaque) anyerror!void {}

    fn executeToolCall(raw: *anyopaque, req: fx.runtime_tool_contracts.ToolExecutionRequest) anyerror!fx.runtime_tool_contracts.ToolExecutionResult {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        self.tool_calls += 1;
        const name = req.call.name;
        const args = req.call.arguments_json;
        const out_alloc = req.result_allocator;

        const intent_calls = [_]fx.types.ToolCall{req.call};
        self.session.appendEvent(self.alloc, .{ .tool_intent = &intent_calls }) catch {};

        emitSse(self.alloc, self.stream_body, "tool_start", .{
            .id = req.call.id,
            .name = name,
            .arguments = args,
        });

        const output = try self.runTool(out_alloc, name, args);

        self.session.appendEvent(self.alloc, .{
            .tool_result = .{
                .id = req.call.id,
                .name = name,
                .failed = false,
                .output = output,
            },
        }) catch {};

        emitSse(self.alloc, self.stream_body, "tool_result", .{
            .id = req.call.id,
            .name = name,
            .output = output,
        });

        self.checkTimeBudget();

        return .{ .model_output = output };
    }

    fn runTool(self: *RuntimeHost, out_alloc: Allocator, name: []const u8, args: []const u8) ![]u8 {
        if (std.mem.eql(u8, name, "read")) {
            const Args = struct { path: []const u8 };
            const parsed = std.json.parseFromSlice(Args, self.alloc, args, .{ .ignore_unknown_fields = true }) catch {
                return out_alloc.dupe(u8, "error: invalid arguments for read");
            };
            defer parsed.deinit();
            if (self.vfs.readFile(parsed.value.path)) |content| {
                return out_alloc.dupe(u8, content);
            }
            return std.fmt.allocPrint(out_alloc, "error: file not found: {s}", .{parsed.value.path});
        }

        if (std.mem.eql(u8, name, "write")) {
            const Args = struct { path: []const u8, content: []const u8 };
            const parsed = std.json.parseFromSlice(Args, self.alloc, args, .{ .ignore_unknown_fields = true }) catch {
                return out_alloc.dupe(u8, "error: invalid arguments for write");
            };
            defer parsed.deinit();
            try self.vfs.writeFile(parsed.value.path, parsed.value.content);
            return std.fmt.allocPrint(out_alloc, "wrote {d} bytes to {s}", .{ parsed.value.content.len, parsed.value.path });
        }

        if (std.mem.eql(u8, name, "edit")) {
            const Args = struct { path: []const u8, old_text: []const u8, new_text: []const u8 };
            const parsed = std.json.parseFromSlice(Args, self.alloc, args, .{ .ignore_unknown_fields = true }) catch {
                return out_alloc.dupe(u8, "error: invalid arguments for edit");
            };
            defer parsed.deinit();
            const ok = try self.vfs.editFile(parsed.value.path, parsed.value.old_text, parsed.value.new_text);
            if (!ok) {
                return std.fmt.allocPrint(out_alloc, "error: edit target not found in {s}", .{parsed.value.path});
            }
            return std.fmt.allocPrint(out_alloc, "edited {s}", .{parsed.value.path});
        }

        if (std.mem.eql(u8, name, "glob")) {
            const Args = struct { pattern: []const u8 = "**/*" };
            const parsed = std.json.parseFromSlice(Args, self.alloc, args, .{ .ignore_unknown_fields = true }) catch {
                return out_alloc.dupe(u8, "error: invalid arguments for glob");
            };
            defer parsed.deinit();
            const matches = try self.vfs.globFiles(self.alloc, parsed.value.pattern);
            defer self.alloc.free(matches);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.alloc);
            for (matches, 0..) |m, idx| {
                if (idx > 0) try buf.append(self.alloc, '\n');
                try buf.appendSlice(self.alloc, m);
            }
            return out_alloc.dupe(u8, buf.items);
        }

        if (std.mem.eql(u8, name, "grep")) {
            const Args = struct {
                pattern: []const u8,
                glob: ?[]const u8 = null,
                case_insensitive: bool = false,
                max_matches: usize = 100,
            };
            const parsed = std.json.parseFromSlice(Args, self.alloc, args, .{ .ignore_unknown_fields = true }) catch {
                return out_alloc.dupe(u8, "error: invalid arguments for grep");
            };
            defer parsed.deinit();
            const result = try self.vfs.grepFiles(
                self.alloc,
                parsed.value.pattern,
                parsed.value.glob,
                parsed.value.case_insensitive,
                parsed.value.max_matches,
            );
            defer self.alloc.free(result);
            return out_alloc.dupe(u8, result);
        }

        return std.fmt.allocPrint(out_alloc, "error: unknown tool {s}", .{name});
    }

    fn publishCommittedFileHandoff(_: *anyopaque, _: fx.file_mutation.CommittedFileHandoff) fx.runtime_tool_contracts.SecondaryPublicationReport {
        return .{ .diff = .published, .tracker = .published };
    }

    fn propagateHistoryTurn(raw: *anyopaque, turn: fx.types.HistoryTurn) anyerror!void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        const duped = try fx.types.dupeHistoryTurn(self.alloc, turn);
        try self.new_turns.append(self.alloc, duped);
        try self.session.appendEvent(self.alloc, .{ .turn_committed = turn });
    }

    fn confirmSessionWriter(_: *anyopaque) anyerror!void {}

    fn propagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) anyerror!void {}

    fn pushEvent(_: *anyopaque, event: fx.worker_runtime.WorkerEvent) anyerror!void {
        fx.worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    }

    fn pushText(raw: *anyopaque, emission: fx.runtime_deps.TextEmission) anyerror!void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        switch (emission) {
            .assistant_source => |text| {
                try self.reply_buf.appendSlice(self.alloc, text);
                emitSse(self.alloc, self.stream_body, "text_delta", .{ .delta = text });
            },
            .operational => |text| {
                if (std.mem.find(u8, text, step_limit_sentinel) != null) {
                    self.needs_continue = true;
                }
            },
            else => {},
        }
    }

    fn pushToolLifecycle(_: *anyopaque, _: fx.types.ToolLifecycleEvent) anyerror!void {}

    fn pushDiffBlock(_: *anyopaque, _: fx.runtime_tool_contracts.DiffEntryPayload) anyerror!void {}

    fn finalizeTurn(
        raw: *anyopaque,
        _: u64,
        outcome: fx.types.TurnPresentationOutcome,
        disposition: ?fx.types.ProviderCompletionDisposition,
    ) anyerror!void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        if (outcome == .paused or (disposition != null and disposition.? == .step_limited)) {
            self.needs_continue = true;
        }
    }

    fn pushSystemNotice(raw: *anyopaque, notice: []const u8) anyerror!void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        if (std.mem.find(u8, notice, step_limit_sentinel) != null) {
            self.needs_continue = true;
        }
    }

    fn markTurnYielded(raw: *anyopaque) anyerror!void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        self.needs_continue = true;
    }

    fn pushCommandOutputComplete(_: *anyopaque, _: ?fx.types.ToolLifecycleId) anyerror!void {}

    fn pushHttpError(raw: *anyopaque, status: std.http.Status, detail: []const u8, _: ?fx.types.CredentialSource) anyerror!void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        if (self.http_error) |prev| self.alloc.free(prev);
        self.http_error = try std.fmt.allocPrint(self.alloc, "HTTP {d}: {s}", .{ @intFromEnum(status), detail });
    }

    fn formatToolError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) anyerror![]const u8 {
        return std.fmt.allocPrint(arena, "{s} failed: {s}", .{ tool_name, @errorName(err) });
    }

    fn reportUsage(raw: *anyopaque, usage: fx.types.Usage) void {
        const self: *RuntimeHost = @ptrCast(@alignCast(raw));
        self.usage.add(usage);
    }
};

fn buildConfiguredProviderJson(alloc: Allocator, base_url: []const u8, model: []const u8, max_tokens: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":");
    try std.json.Stringify.value(base_url, .{}, &out.writer);
    try out.writer.writeAll(",\"auth\":{\"type\":\"none\"},\"model_metadata\":{");
    try std.json.Stringify.value(model, .{}, &out.writer);
    try out.writer.print(":{{\"context_window\":128000,\"max_output_tokens\":{d},\"supports_tool_use\":true}}}}}}}}", .{max_tokens});
    return out.toOwnedSlice();
}

pub fn runTurn(
    alloc: Allocator,
    vfs: *vfs_mod.Vfs,
    session: *journal_store.LoadedSession,
    prompt_text: []const u8,
    options: RunOptions,
) !TurnOutput {
    const started_at = std.Io.Clock.Timestamp.now(fx.io_mod.getIo(), .awake);

    var host_state = RuntimeHost{
        .alloc = alloc,
        .vfs = vfs,
        .session = session,
        .model = options.model,
        .stream_body = options.stream_body,
        .started_at = started_at,
        .max_duration_ms = options.max_duration_ms,
        .usage = session.usage,
    };
    defer host_state.deinit();

    var compute_transport = http_transport.ComputeTransport{
        .alloc = alloc,
        .backend_name = options.backend_name,
        .session_id = vfs.session_id,
        .stream_body = options.stream_body,
        .started_at = started_at,
        .max_duration_ms = options.max_duration_ms,
        .yield_flag = &host_state.yield_flag,
        .needs_continue = &host_state.needs_continue,
    };

    const provider_json = try buildConfiguredProviderJson(alloc, options.base_url, options.model, options.max_tokens);
    defer alloc.free(provider_json);

    var provider_ctx = try fx.host_chat_completions.Context.init(
        alloc,
        compute_transport.transport(),
        provider_json,
    );
    defer provider_ctx.deinit(alloc);

    const def = provider_ctx.definition();
    const provider_bundle = fx.host_chat_completions.bundle(&provider_ctx, def);
    const agent_stream = provider_bundle.agent_stream orelse return error.MissingAgentStream;
    const provider_id = try (fx.model_provider.parse("local") orelse return error.InvalidProvider).bind(provider_ctx.registry);

    var deps = fx.runtime_deps.AgentRuntimeDeps{
        .ctx = &host_state,
        .agent_stream_provider = agent_stream,
        .context_registry = .{ .default_provider = fx.context_contract.empty_provider },
        .context_enabled = false,
        .append_runtime_context = RuntimeHost.appendRuntimeContext,
        .check_tool_availability = RuntimeHost.checkToolAvailability,
        .request_tool_permission = RuntimeHost.requestToolPermission,
        .resolve_tool_action_display_target = RuntimeHost.resolveDisplayTarget,
        .describe_tool_action = RuntimeHost.describeAction,
        .describe_tool_action_completed = RuntimeHost.describeCompleted,
        .describe_tool_action_denied = RuntimeHost.describeDenied,
        .permission_target_for_call = RuntimeHost.permissionTarget,
        .execute_tool_call = RuntimeHost.executeToolCall,
        .publish_committed_file_handoff = RuntimeHost.publishCommittedFileHandoff,
        .propagate_history_turn = RuntimeHost.propagateHistoryTurn,
        .recovery_checkpoint = .{
            .set = RuntimeHost.setRecoveryCheckpoint,
            .clear = RuntimeHost.clearRecoveryCheckpoint,
        },
        .mark_turn_yielded = RuntimeHost.markTurnYielded,
        .finalize_turn = RuntimeHost.finalizeTurn,
        .confirm_session_writer = RuntimeHost.confirmSessionWriter,
        .propagate_grant = RuntimeHost.propagateGrant,
        .push_event = RuntimeHost.pushEvent,
        .push_text = RuntimeHost.pushText,
        .push_tool_lifecycle = RuntimeHost.pushToolLifecycle,
        .push_diff_block = RuntimeHost.pushDiffBlock,
        .push_system_notice = RuntimeHost.pushSystemNotice,
        .push_command_output_complete = RuntimeHost.pushCommandOutputComplete,
        .push_http_error = RuntimeHost.pushHttpError,
        .format_tool_execution_error = RuntimeHost.formatToolError,
        .report_usage = RuntimeHost.reportUsage,
    };

    var cancel_flag = std.atomic.Value(bool).init(false);

    var schema_arena = std.heap.ArenaAllocator.init(alloc);
    defer schema_arena.deinit();
    const empty_workspace = vfs.activeCount() == 0;
    var dynamic_tools_buf: [tool_specs.len]fx.stream_provider.DynamicFunctionTool = undefined;
    var dynamic_tools_len: usize = 0;
    for (tool_specs) |spec| {
        if (empty_workspace and !std.mem.eql(u8, spec.name, "write")) {
            continue;
        }
        const val = try std.json.parseFromSliceLeaky(std.json.Value, schema_arena.allocator(), spec.schema_json, .{});
        dynamic_tools_buf[dynamic_tools_len] = .{
            .name = spec.name,
            .description = spec.description,
            .input_schema = val,
        };
        dynamic_tools_len += 1;
    }
    const dynamic_tools = dynamic_tools_buf[0..dynamic_tools_len];

    const chat_url = try def.chat_url(alloc);
    defer alloc.free(chat_url);

    const manifest = try vfs.formatManifest(alloc);
    defer alloc.free(manifest);
    const base_prompt = options.system_prompt orelse default_base_system_prompt;
    const full_system_prompt = try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ base_prompt, manifest });
    defer alloc.free(full_system_prompt);

    const config = fx.runtime_config.Config{
        .system_prompt = full_system_prompt,
        .gateway_retry_count = 0,
        .gateway_chat_url = chat_url,
        .initial_dynamic_tools = dynamic_tools,
        .toolbox_behind = &.{},
        .provider_capabilities = .{
            .gateway_prompt_caching = false,
            .fx_search = false,
            .vision_fallback = false,
        },
        .agent_step_limit = options.max_steps,
        .step_limit_notice = step_limit_sentinel,
        .cancel_flag = &cancel_flag,
        .yield_flag = &host_state.yield_flag,
        .workspace_root = "/",
        .enforce_response_language = false,
    };

    var agent: fx.runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, session.history);

    const prompt_copy = try alloc.dupe(u8, prompt_text);
    defer alloc.free(prompt_copy);
    const model_copy = try alloc.dupe(u8, options.model);
    defer alloc.free(model_copy);
    const api_key_copy = try alloc.dupe(u8, "");
    defer alloc.free(api_key_copy);
    const history_copy = try journal_store.dupeHistorySlice(alloc, session.history);
    defer fx.types.freeHistoryTurnSlice(alloc, history_copy);

    const job = fx.worker_runtime.QueuedPrompt{
        .turn_id = session.history.len + 1,
        .author = .user,
        .prompt = prompt_copy,
        .images = &.{},
        .model = model_copy,
        .provider = provider_id,
        .api_key = api_key_copy,
        .credential_source = .host_managed,
        .permission_mode = .yolo,
        .history = history_copy,
        .grants = &.{},
    };

    const lifecycle = fx.runtime_lifecycle.LifecycleContext{
        .view = fx.hooks.RuntimeView.empty(),
        .scope = .{
            .kind = .acp,
            .workspace_root = "/",
        },
        .outcome_allocator = alloc,
        .libfx = true,
    };

    fx.runtime_orchestrator.processAgentPrompt(
        &agent,
        &deps,
        null,
        lifecycle,
        config,
        job,
    ) catch |err| {
        if (err == error.TurnYielded) {
            host_state.needs_continue = true;
        } else {
            return err;
        }
    };

    const reply = try host_state.reply_buf.toOwnedSlice(alloc);
    errdefer alloc.free(reply);
    const new_turns = try host_state.new_turns.toOwnedSlice(alloc);
    errdefer fx.types.freeHistoryTurnSlice(alloc, new_turns);

    var combined: std.ArrayList(fx.types.HistoryTurn) = .empty;
    errdefer {
        fx.types.freeHistoryTurnSlice(alloc, combined.items);
        combined.deinit(alloc);
    }
    for (session.history) |t| {
        try combined.append(alloc, try fx.types.dupeHistoryTurn(alloc, t));
    }
    for (new_turns) |t| {
        try combined.append(alloc, try fx.types.dupeHistoryTurn(alloc, t));
    }
    const full_history = try combined.toOwnedSlice(alloc);
    errdefer fx.types.freeHistoryTurnSlice(alloc, full_history);
    const http_err = host_state.http_error;
    host_state.http_error = null;

    return .{
        .status = if (host_state.needs_continue) "continue" else "completed",
        .reply = reply,
        .tool_calls = host_state.tool_calls,
        .new_turns = new_turns,
        .full_history = full_history,
        .usage = host_state.usage,
        .http_error = http_err,
    };
}
