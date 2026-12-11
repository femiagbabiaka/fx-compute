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
    secret_store_name: ?[]const u8 = "llm_secrets",
    secret_key_name: []const u8 = "api_key",
    slots: [8]Slot = @splat(.{}),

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

        self.slots[slot_idx] = .{
            .in_use = true,
            .status = status_code,
            .resp_handle = sent.resp,
            .body_handle = sent.body,
            .retry_after = retry_after,
        };
        return @intCast(slot_idx);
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
