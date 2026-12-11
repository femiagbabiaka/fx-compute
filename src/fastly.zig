const std = @import("std");

const Allocator = std.mem.Allocator;

pub const FastlyStatus = enum(u32) {
    ok = 0,
    error_generic = 1,
    inval = 2,
    badf = 3,
    buflen = 4,
    unsupported = 5,
    badalign = 6,
    httpinvalid = 7,
    httpuser = 8,
    httpincomplete = 9,
    none = 10,
    httpheadtoolarge = 11,
    httpinvalidstatus = 12,
    limitexceeded = 13,
    again = 14,
    _,
};

pub const BodyWriteEnd = enum(u32) {
    back = 0,
    front = 1,
};

pub const KvError = enum(u32) {
    uninitialized = 0,
    ok = 1,
    bad_request = 2,
    not_found = 3,
    precondition_failed = 4,
    payload_too_large = 5,
    internal_error = 6,
    too_many_requests = 7,
    _,
};

pub const KvLookupConfig = extern struct {
    reserved: u32 = 0,
};

pub const KvInsertMode = enum(u32) {
    overwrite = 0,
    add = 1,
    append = 2,
    prepend = 3,
};

pub const KvInsertConfig = extern struct {
    mode: KvInsertMode = .overwrite,
    unused: u32 = 0,
    metadata: ?[*]const u8 = null,
    metadata_len: u32 = 0,
    time_to_live_sec: u32 = 0,
    if_generation_match: u64 = 0,
};

pub const kv_insert_opt_if_generation_match: u32 = 1 << 5;

pub const KvDeleteConfig = extern struct {
    reserved: u32 = 0,
};

pub const KvListMode = enum(u32) {
    strong = 0,
    eventual = 1,
};

pub const KvListConfig = extern struct {
    mode: KvListMode = .strong,
    cursor: ?[*]const u8 = null,
    cursor_len: u32 = 0,
    limit: u32 = 0,
    prefix: ?[*]const u8 = null,
    prefix_len: u32 = 0,
};

pub const kv_list_opt_cursor: u32 = 1 << 1;
pub const kv_list_opt_limit: u32 = 1 << 2;
pub const kv_list_opt_prefix: u32 = 1 << 3;

pub const RequestHandle = u32;
pub const ResponseHandle = u32;
pub const BodyHandle = u32;
pub const KvStoreHandle = u32;
pub const KvLookupHandle = u32;
pub const KvInsertHandle = u32;
pub const KvDeleteHandle = u32;
pub const KvListHandle = u32;
pub const SecretStoreHandle = u32;
pub const SecretHandle = u32;
pub const ConfigStoreHandle = u32;

pub const Error = error{
    FastlyAbiError,
    FastlyHttpError,
    FastlyKvError,
    FastlyKvListError,
    FastlyKvLookupError,
    FastlyKvInsertError,
    FastlySecretError,
    FastlyConfigError,
};

const abi_raw = struct {
    extern "fastly_abi" fn init(abi_version: u64) FastlyStatus;
};

pub fn abiInit() Error!void {
    if (abi_raw.init(1) != .ok) return error.FastlyAbiError;
}

pub const http_req = struct {
    const raw = struct {
        extern "fastly_http_req" fn body_downstream_get(req_out: *RequestHandle, body_out: *BodyHandle) FastlyStatus;
        extern "fastly_http_req" fn new(req_out: *RequestHandle) FastlyStatus;
        extern "fastly_http_req" fn method_get(req: RequestHandle, buf: [*]u8, buf_len: usize, nwritten_out: *usize) FastlyStatus;
        extern "fastly_http_req" fn method_set(req: RequestHandle, method: [*]const u8, method_len: usize) FastlyStatus;
        extern "fastly_http_req" fn uri_get(req: RequestHandle, buf: [*]u8, buf_len: usize, nwritten_out: *usize) FastlyStatus;
        extern "fastly_http_req" fn uri_set(req: RequestHandle, uri: [*]const u8, uri_len: usize) FastlyStatus;
        extern "fastly_http_req" fn header_value_get(req: RequestHandle, name: [*]const u8, name_len: usize, value: [*]u8, value_max_len: usize, nwritten_out: *usize) FastlyStatus;
        extern "fastly_http_req" fn header_append(req: RequestHandle, name: [*]const u8, name_len: usize, value: [*]const u8, value_len: usize) FastlyStatus;
        extern "fastly_http_req" fn send(req: RequestHandle, body: BodyHandle, backend: [*]const u8, backend_len: usize, resp_out: *ResponseHandle, resp_body_out: *BodyHandle) FastlyStatus;
    };

    pub fn getDownstream() Error!struct { req: RequestHandle, body: BodyHandle } {
        var req: RequestHandle = 0;
        var body: BodyHandle = 0;
        if (raw.body_downstream_get(&req, &body) != .ok) return error.FastlyHttpError;
        return .{ .req = req, .body = body };
    }

    pub fn create() Error!RequestHandle {
        var req: RequestHandle = 0;
        if (raw.new(&req) != .ok) return error.FastlyHttpError;
        return req;
    }

    pub fn getMethod(req: RequestHandle, buf: []u8) Error![]const u8 {
        var nwritten: usize = 0;
        if (raw.method_get(req, buf.ptr, buf.len, &nwritten) != .ok) return error.FastlyHttpError;
        return buf[0..nwritten];
    }

    pub fn setMethod(req: RequestHandle, method: []const u8) Error!void {
        if (raw.method_set(req, method.ptr, method.len) != .ok) return error.FastlyHttpError;
    }

    pub fn getUri(req: RequestHandle, buf: []u8) Error![]const u8 {
        var nwritten: usize = 0;
        if (raw.uri_get(req, buf.ptr, buf.len, &nwritten) != .ok) return error.FastlyHttpError;
        return buf[0..nwritten];
    }

    pub fn setUri(req: RequestHandle, uri: []const u8) Error!void {
        if (raw.uri_set(req, uri.ptr, uri.len) != .ok) return error.FastlyHttpError;
    }

    pub fn getHeaderValue(req: RequestHandle, name: []const u8, buf: []u8) ?[]const u8 {
        var nwritten: usize = 0;
        const st = raw.header_value_get(req, name.ptr, name.len, buf.ptr, buf.len, &nwritten);
        if (st != .ok) return null;
        return buf[0..nwritten];
    }

    pub fn appendHeader(req: RequestHandle, name: []const u8, value: []const u8) Error!void {
        if (raw.header_append(req, name.ptr, name.len, value.ptr, value.len) != .ok) return error.FastlyHttpError;
    }

    pub fn sendToBackend(req: RequestHandle, body: BodyHandle, backend: []const u8) Error!struct { resp: ResponseHandle, body: BodyHandle } {
        var resp: ResponseHandle = 0;
        var resp_body: BodyHandle = 0;
        if (raw.send(req, body, backend.ptr, backend.len, &resp, &resp_body) != .ok) return error.FastlyHttpError;
        return .{ .resp = resp, .body = resp_body };
    }
};

pub const http_resp = struct {
    const raw = struct {
        extern "fastly_http_resp" fn new(resp_out: *ResponseHandle) FastlyStatus;
        extern "fastly_http_resp" fn status_set(resp: ResponseHandle, status: u16) FastlyStatus;
        extern "fastly_http_resp" fn status_get(resp: ResponseHandle, status_out: *u16) FastlyStatus;
        extern "fastly_http_resp" fn header_append(resp: ResponseHandle, name: [*]const u8, name_len: usize, value: [*]const u8, value_len: usize) FastlyStatus;
        extern "fastly_http_resp" fn header_value_get(resp: ResponseHandle, name: [*]const u8, name_len: usize, value: [*]u8, value_max_len: usize, nwritten_out: *usize) FastlyStatus;
        extern "fastly_http_resp" fn send_downstream(resp: ResponseHandle, body: BodyHandle, streaming: u32) FastlyStatus;
    };

    pub fn create() Error!ResponseHandle {
        var resp: ResponseHandle = 0;
        if (raw.new(&resp) != .ok) return error.FastlyHttpError;
        return resp;
    }

    pub fn setStatus(resp: ResponseHandle, status: u16) Error!void {
        if (raw.status_set(resp, status) != .ok) return error.FastlyHttpError;
    }

    pub fn getStatus(resp: ResponseHandle) Error!u16 {
        var status: u16 = 0;
        if (raw.status_get(resp, &status) != .ok) return error.FastlyHttpError;
        return status;
    }

    pub fn appendHeader(resp: ResponseHandle, name: []const u8, value: []const u8) Error!void {
        if (raw.header_append(resp, name.ptr, name.len, value.ptr, value.len) != .ok) return error.FastlyHttpError;
    }

    pub fn getHeaderValue(resp: ResponseHandle, name: []const u8, buf: []u8) ?[]const u8 {
        var nwritten: usize = 0;
        const st = raw.header_value_get(resp, name.ptr, name.len, buf.ptr, buf.len, &nwritten);
        if (st != .ok) return null;
        return buf[0..nwritten];
    }

    pub fn sendDownstream(resp: ResponseHandle, body: BodyHandle, streaming: bool) Error!void {
        if (raw.send_downstream(resp, body, if (streaming) 1 else 0) != .ok) return error.FastlyHttpError;
    }
};

pub const http_body = struct {
    const raw = struct {
        extern "fastly_http_body" fn new(handle_out: *BodyHandle) FastlyStatus;
        extern "fastly_http_body" fn read(handle: BodyHandle, buf: [*]u8, buf_len: usize, nread_out: *usize) FastlyStatus;
        extern "fastly_http_body" fn write(handle: BodyHandle, buf: [*]const u8, buf_len: usize, end: BodyWriteEnd, nwritten_out: *usize) FastlyStatus;
        extern "fastly_http_body" fn close(handle: BodyHandle) FastlyStatus;
    };

    pub fn create() Error!BodyHandle {
        var handle: BodyHandle = 0;
        if (raw.new(&handle) != .ok) return error.FastlyHttpError;
        return handle;
    }

    pub fn readChunk(handle: BodyHandle, buf: []u8) Error!usize {
        var nread: usize = 0;
        if (raw.read(handle, buf.ptr, buf.len, &nread) != .ok) return error.FastlyHttpError;
        return nread;
    }

    pub fn writeAll(handle: BodyHandle, data: []const u8) Error!void {
        var offset: usize = 0;
        while (offset < data.len) {
            var nwritten: usize = 0;
            if (raw.write(handle, data.ptr + offset, data.len - offset, .back, &nwritten) != .ok) {
                return error.FastlyHttpError;
            }
            if (nwritten == 0) return error.FastlyHttpError;
            offset += nwritten;
        }
    }

    pub fn readAll(alloc: Allocator, handle: BodyHandle) (Allocator.Error || Error)![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = try readChunk(handle, &buf);
            if (n == 0) break;
            try out.appendSlice(alloc, buf[0..n]);
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn closeHandle(handle: BodyHandle) void {
        _ = raw.close(handle);
    }
};

pub const kv_store = struct {
    const raw = struct {
        extern "fastly_kv_store" fn open(name: [*]const u8, name_len: usize, handle_out: *KvStoreHandle) FastlyStatus;
        extern "fastly_kv_store" fn lookup(store: KvStoreHandle, key: [*]const u8, key_len: usize, mask: u32, config: *const KvLookupConfig, handle_out: *KvLookupHandle) FastlyStatus;
        extern "fastly_kv_store" fn lookup_wait_v2(handle: KvLookupHandle, body_out: *BodyHandle, meta_buf: [*]u8, meta_len: usize, nwritten_out: *usize, gen_out: *u64, err_out: *KvError) FastlyStatus;
        extern "fastly_kv_store" fn insert(store: KvStoreHandle, key: [*]const u8, key_len: usize, body: BodyHandle, mask: u32, config: *const KvInsertConfig, handle_out: *KvInsertHandle) FastlyStatus;
        extern "fastly_kv_store" fn insert_wait(handle: KvInsertHandle, err_out: *KvError) FastlyStatus;
        extern "fastly_kv_store" fn delete(store: KvStoreHandle, key: [*]const u8, key_len: usize, mask: u32, config: *const KvDeleteConfig, handle_out: *KvDeleteHandle) FastlyStatus;
        extern "fastly_kv_store" fn delete_wait(handle: KvDeleteHandle, err_out: *KvError) FastlyStatus;
        extern "fastly_kv_store" fn list(store: KvStoreHandle, mask: u32, config: *const KvListConfig, handle_out: *KvListHandle) FastlyStatus;
        extern "fastly_kv_store" fn list_wait(handle: KvListHandle, body_out: *BodyHandle, err_out: *KvError) FastlyStatus;
    };

    pub const LookupResult = struct {
        value: []u8,
        generation: u64,
    };

    pub const LastError = struct {
        op: []const u8 = "",
        status: u32 = 0,
        kv_err: u32 = 0,
    };

    pub var last_error: LastError = .{};

    fn recordError(op: []const u8, st: FastlyStatus, kv_err: KvError) void {
        last_error = .{
            .op = op,
            .status = @intFromEnum(st),
            .kv_err = @intFromEnum(kv_err),
        };
    }

    pub fn openStore(name: []const u8) Error!KvStoreHandle {
        var handle: KvStoreHandle = 0;
        const st = raw.open(name.ptr, name.len, &handle);
        if (st != .ok) {
            recordError("open", st, .uninitialized);
            return error.FastlyKvError;
        }
        return handle;
    }

    fn isTransientKvFailure(st: FastlyStatus, kv_err: KvError) bool {
        return st == .error_generic or kv_err == .internal_error or kv_err == .too_many_requests;
    }

    fn kvBackoff(attempt: u8) void {
        const ms: i64 = @as(i64, 150) << @intCast(attempt);
        std.Io.sleep(@import("fx").io_mod.getIo(), .fromMilliseconds(ms), .awake) catch {};
    }

    pub fn getWithGeneration(alloc: Allocator, store: KvStoreHandle, key: []const u8) (Allocator.Error || Error)!?LookupResult {
        const cfg = KvLookupConfig{};
        var attempt: u8 = 0;
        while (true) {
            var lookup_handle: KvLookupHandle = 0;
            const st1 = raw.lookup(store, key.ptr, key.len, 0, &cfg, &lookup_handle);
            if (st1 != .ok) {
                if (isTransientKvFailure(st1, .uninitialized) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("lookup", st1, .uninitialized);
                return error.FastlyKvLookupError;
            }
            var body_handle: BodyHandle = 0;
            var meta_buf: [2048]u8 = undefined;
            var meta_written: usize = 0;
            var generation: u64 = 0;
            var kv_err: KvError = .uninitialized;
            const st2 = raw.lookup_wait_v2(lookup_handle, &body_handle, &meta_buf, meta_buf.len, &meta_written, &generation, &kv_err);
            if (st2 != .ok) {
                if (isTransientKvFailure(st2, kv_err) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("lookup_wait_v2", st2, kv_err);
                return error.FastlyKvLookupError;
            }
            if (kv_err == .not_found) return null;
            if (kv_err != .ok) {
                if (isTransientKvFailure(st2, kv_err) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("lookup_wait_v2", st2, kv_err);
                return error.FastlyKvLookupError;
            }
            defer http_body.closeHandle(body_handle);
            const value = try http_body.readAll(alloc, body_handle);
            return .{ .value = value, .generation = generation };
        }
    }

    pub fn get(alloc: Allocator, store: KvStoreHandle, key: []const u8) (Allocator.Error || Error)!?[]u8 {
        const res = try getWithGeneration(alloc, store, key) orelse return null;
        return res.value;
    }

    pub fn put(store: KvStoreHandle, key: []const u8, value: []const u8) Error!void {
        var attempt: u8 = 0;
        while (true) {
            const body = try http_body.create();
            errdefer http_body.closeHandle(body);
            try http_body.writeAll(body, value);
            const cfg = KvInsertConfig{};
            var insert_handle: KvInsertHandle = 0;
            const st1 = raw.insert(store, key.ptr, key.len, body, 0, &cfg, &insert_handle);
            if (st1 != .ok) {
                if (isTransientKvFailure(st1, .uninitialized) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("insert", st1, .uninitialized);
                return error.FastlyKvInsertError;
            }
            var kv_err: KvError = .uninitialized;
            const st2 = raw.insert_wait(insert_handle, &kv_err);
            if (st2 != .ok or kv_err != .ok) {
                if (isTransientKvFailure(st2, kv_err) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("insert_wait", st2, kv_err);
                return error.FastlyKvInsertError;
            }
            return;
        }
    }

    pub fn putIfGenerationMatch(store: KvStoreHandle, key: []const u8, value: []const u8, expected_generation: ?u64) Error!bool {
        var attempt: u8 = 0;
        while (true) {
            const body = try http_body.create();
            errdefer http_body.closeHandle(body);
            try http_body.writeAll(body, value);
            var mask: u32 = 0;
            var cfg = KvInsertConfig{};
            if (expected_generation) |gen| {
                cfg.mode = .overwrite;
                cfg.if_generation_match = gen;
                mask = kv_insert_opt_if_generation_match;
            } else {
                cfg.mode = .add;
            }
            var insert_handle: KvInsertHandle = 0;
            const st1 = raw.insert(store, key.ptr, key.len, body, mask, &cfg, &insert_handle);
            if (st1 != .ok) {
                if (isTransientKvFailure(st1, .uninitialized) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("insert_cas", st1, .uninitialized);
                return error.FastlyKvInsertError;
            }
            var kv_err: KvError = .uninitialized;
            const st2 = raw.insert_wait(insert_handle, &kv_err);
            if (st2 != .ok) {
                if (isTransientKvFailure(st2, kv_err) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("insert_cas_wait", st2, kv_err);
                return error.FastlyKvInsertError;
            }
            if (kv_err == .precondition_failed) return false;
            if (kv_err != .ok) {
                if (isTransientKvFailure(st2, kv_err) and attempt < 2) {
                    kvBackoff(attempt);
                    attempt += 1;
                    continue;
                }
                recordError("insert_cas_wait", st2, kv_err);
                return error.FastlyKvInsertError;
            }
            return true;
        }
    }

    pub fn remove(store: KvStoreHandle, key: []const u8) Error!void {
        const cfg = KvDeleteConfig{};
        var del_handle: KvDeleteHandle = 0;
        const st1 = raw.delete(store, key.ptr, key.len, 0, &cfg, &del_handle);
        if (st1 != .ok) {
            recordError("delete", st1, .uninitialized);
            return error.FastlyKvError;
        }
        var kv_err: KvError = .uninitialized;
        const st2 = raw.delete_wait(del_handle, &kv_err);
        if (st2 != .ok or (kv_err != .ok and kv_err != .not_found)) {
            recordError("delete_wait", st2, kv_err);
            return error.FastlyKvError;
        }
    }

    pub fn listKeysJson(alloc: Allocator, store: KvStoreHandle, prefix: []const u8, cursor: ?[]const u8) (Allocator.Error || Error)![]u8 {
        var mask: u32 = kv_list_opt_prefix;
        var cfg = KvListConfig{
            .mode = .eventual,
            .prefix = prefix.ptr,
            .prefix_len = @intCast(prefix.len),
        };
        if (cursor) |c| {
            mask |= kv_list_opt_cursor;
            cfg.cursor = c.ptr;
            cfg.cursor_len = @intCast(c.len);
        }
        var list_handle: KvListHandle = 0;
        const st1 = raw.list(store, mask, &cfg, &list_handle);
        if (st1 != .ok) {
            recordError("list", st1, .uninitialized);
            return error.FastlyKvListError;
        }
        var body_handle: BodyHandle = 0;
        var kv_err: KvError = .uninitialized;
        const st2 = raw.list_wait(list_handle, &body_handle, &kv_err);
        if (st2 != .ok or kv_err != .ok) {
            recordError("list_wait", st2, kv_err);
            return error.FastlyKvListError;
        }
        defer http_body.closeHandle(body_handle);
        return try http_body.readAll(alloc, body_handle);
    }
};

pub const secret_store = struct {
    const raw = struct {
        extern "fastly_secret_store" fn open(name: [*]const u8, name_len: usize, handle_out: *SecretStoreHandle) FastlyStatus;
        extern "fastly_secret_store" fn get(store: SecretStoreHandle, key: [*]const u8, key_len: usize, handle_out: *SecretHandle) FastlyStatus;
        extern "fastly_secret_store" fn plaintext(secret: SecretHandle, buf: [*]u8, buf_len: usize, nwritten_out: *usize) FastlyStatus;
    };

    pub fn readSecret(alloc: Allocator, store_name: []const u8, secret_name: []const u8) ?[]u8 {
        var store: SecretStoreHandle = 0;
        if (raw.open(store_name.ptr, store_name.len, &store) != .ok) return null;
        var sec: SecretHandle = 0;
        if (raw.get(store, secret_name.ptr, secret_name.len, &sec) != .ok) return null;
        var buf: [4096]u8 = undefined;
        var nwritten: usize = 0;
        if (raw.plaintext(sec, &buf, buf.len, &nwritten) != .ok) return null;
        return alloc.dupe(u8, buf[0..nwritten]) catch null;
    }
};

pub const config_store = struct {
    const raw = struct {
        extern "fastly_config_store" fn open(name: [*]const u8, name_len: usize, handle_out: *ConfigStoreHandle) FastlyStatus;
        extern "fastly_config_store" fn get(store: ConfigStoreHandle, key: [*]const u8, key_len: usize, buf: [*]u8, buf_len: usize, nwritten_out: *usize) FastlyStatus;
    };

    pub fn openStore(name: []const u8) ?ConfigStoreHandle {
        var handle: ConfigStoreHandle = 0;
        if (raw.open(name.ptr, name.len, &handle) != .ok) return null;
        return handle;
    }

    pub fn get(alloc: Allocator, store: ConfigStoreHandle, key: []const u8) ?[]u8 {
        var buf: [4096]u8 = undefined;
        var nwritten: usize = 0;
        if (raw.get(store, key.ptr, key.len, &buf, buf.len, &nwritten) != .ok) return null;
        return alloc.dupe(u8, buf[0..nwritten]) catch null;
    }
};
