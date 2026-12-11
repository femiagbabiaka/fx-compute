const std = @import("std");
const fastly = @import("fastly.zig");

const Allocator = std.mem.Allocator;

pub const ServiceConfig = struct {
    llm_backend: []u8,
    llm_base_url: []u8,
    llm_model: []u8,
    caller_token: ?[]u8,

    pub fn load(alloc: Allocator) !ServiceConfig {
        var llm_backend: ?[]u8 = null;
        errdefer if (llm_backend) |v| alloc.free(v);
        var llm_base_url: ?[]u8 = null;
        errdefer if (llm_base_url) |v| alloc.free(v);
        var llm_model: ?[]u8 = null;
        errdefer if (llm_model) |v| alloc.free(v);
        var caller_token: ?[]u8 = null;
        errdefer if (caller_token) |v| alloc.free(v);

        if (fastly.config_store.openStore("fx_config")) |store| {
            llm_backend = fastly.config_store.get(alloc, store, "llm_backend");
            llm_base_url = fastly.config_store.get(alloc, store, "llm_base_url");
            llm_model = fastly.config_store.get(alloc, store, "llm_model");
            if (fastly.config_store.get(alloc, store, "auth_token")) |tok| {
                if (tok.len > 0) {
                    caller_token = tok;
                } else {
                    alloc.free(tok);
                }
            }
        }

        if (fastly.secret_store.readSecret(alloc, "fx_secrets", "caller_token")) |tok| {
            if (tok.len > 0) {
                if (caller_token) |prev| alloc.free(prev);
                caller_token = tok;
            } else {
                alloc.free(tok);
            }
        }

        return .{
            .llm_backend = llm_backend orelse try alloc.dupe(u8, "llm"),
            .llm_base_url = llm_base_url orelse try alloc.dupe(u8, "http://127.0.0.1:18080/v1/"),
            .llm_model = llm_model orelse try alloc.dupe(u8, "mock-coder"),
            .caller_token = caller_token,
        };
    }

    pub fn deinit(self: *ServiceConfig, alloc: Allocator) void {
        alloc.free(self.llm_backend);
        alloc.free(self.llm_base_url);
        alloc.free(self.llm_model);
        if (self.caller_token) |t| alloc.free(t);
    }

    pub fn isAuthorized(self: *const ServiceConfig, req: fastly.RequestHandle) bool {
        const expected = self.caller_token orelse return true;
        var hdr_buf: [1024]u8 = undefined;
        const auth = fastly.http_req.getHeaderValue(req, "authorization", &hdr_buf) orelse return false;
        const trimmed = std.mem.trim(u8, auth, " \t\r\n");
        const prefix = "Bearer ";
        if (!std.mem.startsWith(u8, trimmed, prefix)) return false;
        return std.mem.eql(u8, trimmed[prefix.len..], expected);
    }
};
