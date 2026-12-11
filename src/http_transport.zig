const std = @import("std");
const fx = @import("fx");
const fastly = @import("fastly.zig");

const Allocator = std.mem.Allocator;

const Slot = struct {
    in_use: bool = false,
    status: u16 = 0,
    resp_handle: fastly.ResponseHandle = 0,
    body_handle: fastly.BodyHandle = 0,
    retry_after: i32 = -1,
};

pub const ComputeTransport = struct {
    alloc: Allocator,
    backend_name: []const u8 = "llm",
    session_id: ?[]const u8 = null,
    stream_body: ?fastly.BodyHandle = null,
    started_at: ?std.Io.Clock.Timestamp = null,
    max_duration_ms: u64 = 60_000,
    yield_flag: ?*std.atomic.Value(bool) = null,
    needs_continue: ?*bool = null,
    requests_sent: usize = 0,
    max_retries: u8 = 3,
    secret_store_name: ?[]const u8 = "llm_secrets",
    secret_key_name: []const u8 = "api_key",
    slots: [8]Slot = @splat(.{}),

    fn budgetExceeded(self: *const ComputeTransport) bool {
        const started = self.started_at orelse return false;
        const now = std.Io.Clock.Timestamp.now(fx.io_mod.getIo(), .awake);
        const elapsed_ns = started.durationTo(now).raw.nanoseconds;
        if (elapsed_ns < 0) return false;
        const elapsed_ms: u64 = @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms));
        return elapsed_ms >= self.max_duration_ms;
    }

    pub fn transport(self: *ComputeTransport) fx.host_stream_provider.Transport {
        return .{
            .context = self,
            .open_fn = openFn,
            .status_fn = statusFn,
            .next_fn = nextFn,
            .close_fn = closeFn,
            .retry_after_fn = retryAfterFn,
        };
    }

    fn allocSlot(self: *ComputeTransport) ?usize {
        for (&self.slots, 0..) |*slot, idx| {
            if (!slot.in_use) {
                slot.* = .{ .in_use = true };
                return idx;
            }
        }
        return null;
    }

    fn emitRetrySse(self: *ComputeTransport, status_code: u16, retry_after_ms: u64, attempt: u8) void {
        const body = self.stream_body orelse return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        out.writer.writeAll("event: llm_retry\ndata: ") catch return;
        std.json.Stringify.value(.{
            .status = status_code,
            .retry_after_ms = retry_after_ms,
            .attempt = attempt,
        }, .{}, &out.writer) catch return;
        out.writer.writeAll("\n\n") catch return;
        fastly.http_body.writeAll(body, out.writer.buffered()) catch {};
    }

    fn isRetryableStatus(status_code: u16) bool {
        return status_code == 429 or status_code == 500 or status_code == 502 or status_code == 503 or status_code == 504;
    }

    fn sendOnce(
        self: *ComputeTransport,
        method: []const u8,
        url: []const u8,
        headers_json: []const u8,
        body: []const u8,
    ) !struct { status: u16, resp: fastly.ResponseHandle, body: fastly.BodyHandle, retry_after: i32 } {
        const req = try fastly.http_req.create();
        try fastly.http_req.setMethod(req, method);
        try fastly.http_req.setUri(req, url);

        var has_auth = false;
        var has_ua = false;
        if (headers_json.len > 0) {
            const parsed = std.json.parseFromSlice(
                []const struct { name: []const u8, value: []const u8 },
                self.alloc,
                headers_json,
                .{ .ignore_unknown_fields = true },
            ) catch null;
            if (parsed) |p| {
                defer p.deinit();
                for (p.value) |hdr| {
                    if (std.ascii.eqlIgnoreCase(hdr.name, "authorization")) has_auth = true;
                    if (std.ascii.eqlIgnoreCase(hdr.name, "user-agent")) has_ua = true;
                    try fastly.http_req.appendHeader(req, hdr.name, hdr.value);
                }
            }
        }

        if (!has_ua) {
            try fastly.http_req.appendHeader(req, "user-agent", "fx-compute/0.1.0");
        }

        if (self.session_id) |sid| {
            try fastly.http_req.appendHeader(req, "x-opencode-session", sid);
        }

        if (!has_auth) {
            if (self.secret_store_name) |store_name| {
                if (fastly.secret_store.readSecret(self.alloc, store_name, self.secret_key_name)) |api_key| {
                    defer self.alloc.free(api_key);
                    const auth_val = try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{api_key});
                    defer self.alloc.free(auth_val);
                    try fastly.http_req.appendHeader(req, "authorization", auth_val);
                }
            }
        }

        const req_body = try fastly.http_body.create();
        if (body.len > 0) {
            try fastly.http_body.writeAll(req_body, body);
        }

        const sent = try fastly.http_req.sendToBackend(req, req_body, self.backend_name);
        const status_code = try fastly.http_resp.getStatus(sent.resp);

        var retry_after: i32 = -1;
        var ra_buf: [32]u8 = undefined;
        if (fastly.http_resp.getHeaderValue(sent.resp, "retry-after", &ra_buf)) |ra_str| {
            retry_after = std.fmt.parseInt(i32, std.mem.trim(u8, ra_str, " \t\r\n"), 10) catch -1;
        }

        return .{
            .status = status_code,
            .resp = sent.resp,
            .body = sent.body,
            .retry_after = retry_after,
        };
    }

    fn openFn(
        raw: ?*anyopaque,
        method: []const u8,
        url: []const u8,
        headers_json: []const u8,
        body: []const u8,
    ) anyerror!i32 {
        const self: *ComputeTransport = @ptrCast(@alignCast(raw orelse return error.InvalidContext));
        const slot_idx = self.allocSlot() orelse return error.TooManyOpenStreams;
        errdefer self.slots[slot_idx].in_use = false;

        if (self.requests_sent > 0 and self.budgetExceeded()) {
            if (self.yield_flag) |yf| yf.store(true, .seq_cst);
            if (self.needs_continue) |nc| nc.* = true;
            return error.TurnYielded;
        }
        self.requests_sent += 1;

        var attempt: u8 = 0;
        while (true) {
            const res = try self.sendOnce(method, url, headers_json, body);
            if (isRetryableStatus(res.status) and attempt < self.max_retries) {
                attempt += 1;
                fastly.http_body.closeHandle(res.body);
                if (self.budgetExceeded()) {
                    if (self.yield_flag) |yf| yf.store(true, .seq_cst);
                    if (self.needs_continue) |nc| nc.* = true;
                    return error.TurnYielded;
                }
                const delay_ms: u64 = if (res.retry_after >= 0)
                    @min(@as(u64, @intCast(res.retry_after)) * 1000, 10_000)
                else
                    @min(@as(u64, 250) << @intCast(attempt - 1), 4_000);
                self.emitRetrySse(res.status, delay_ms, attempt);
                if (delay_ms > 0) {
                    std.Io.sleep(fx.io_mod.getIo(), .fromMilliseconds(@intCast(delay_ms)), .awake) catch {};
                }
                continue;
            }
            self.slots[slot_idx] = .{
                .in_use = true,
                .status = res.status,
                .resp_handle = res.resp,
                .body_handle = res.body,
                .retry_after = res.retry_after,
            };
            return @intCast(slot_idx);
        }
    }

    fn statusFn(raw: ?*anyopaque, handle: i32, status_out: *u16) i32 {
        const self: *ComputeTransport = @ptrCast(@alignCast(raw orelse return -1));
        if (handle < 0 or handle >= @as(i32, @intCast(self.slots.len))) return -1;
        const slot = &self.slots[@intCast(handle)];
        if (!slot.in_use) return -1;
        status_out.* = slot.status;
        return 1;
    }

    fn nextFn(raw: ?*anyopaque, handle: i32, out: []u8) i32 {
        const self: *ComputeTransport = @ptrCast(@alignCast(raw orelse return -1));
        if (handle < 0 or handle >= @as(i32, @intCast(self.slots.len))) return -1;
        const slot = &self.slots[@intCast(handle)];
        if (!slot.in_use) return -1;
        const n = fastly.http_body.readChunk(slot.body_handle, out) catch return -1;
        return @intCast(n);
    }

    fn closeFn(raw: ?*anyopaque, handle: i32) void {
        const self: *ComputeTransport = @ptrCast(@alignCast(raw orelse return));
        if (handle < 0 or handle >= @as(i32, @intCast(self.slots.len))) return;
        const slot = &self.slots[@intCast(handle)];
        if (!slot.in_use) return;
        fastly.http_body.closeHandle(slot.body_handle);
        slot.in_use = false;
    }

    fn retryAfterFn(raw: ?*anyopaque, handle: i32) i32 {
        const self: *ComputeTransport = @ptrCast(@alignCast(raw orelse return -1));
        if (handle < 0 or handle >= @as(i32, @intCast(self.slots.len))) return -1;
        const slot = &self.slots[@intCast(handle)];
        if (!slot.in_use) return -1;
        return slot.retry_after;
    }
};
