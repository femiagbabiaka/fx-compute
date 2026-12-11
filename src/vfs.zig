const std = @import("std");
const fastly = @import("fastly.zig");

const Allocator = std.mem.Allocator;

pub const Entry = struct {
    content: []u8,
    dirty: bool = false,
    deleted: bool = false,
};

pub const Vfs = struct {
    alloc: Allocator,
    store: ?fastly.KvStoreHandle,
    session_id: []const u8,
    files: std.StringHashMapUnmanaged(Entry) = .empty,
    hydrated_count: usize = 0,
    flushed_count: usize = 0,

    pub fn init(alloc: Allocator, store: ?fastly.KvStoreHandle, session_id: []const u8) Vfs {
        return .{
            .alloc = alloc,
            .store = store,
            .session_id = session_id,
        };
    }

    pub fn deinit(self: *Vfs) void {
        var it = self.files.iterator();
        while (it.next()) |kv| {
            self.alloc.free(kv.key_ptr.*);
            self.alloc.free(kv.value_ptr.content);
        }
        self.files.deinit(self.alloc);
    }

    pub fn normalizePath(path: []const u8) []const u8 {
        var p = std.mem.trim(u8, path, " \t\r\n");
        while (std.mem.startsWith(u8, p, "/")) p = p[1..];
        while (std.mem.startsWith(u8, p, "./")) p = p[2..];
        return p;
    }

    pub fn encodeB64Url(alloc: Allocator, input: []const u8) ![]u8 {
        const encoder = std.base64.url_safe_no_pad.Encoder;
        const out = try alloc.alloc(u8, encoder.calcSize(input.len));
        _ = encoder.encode(out, input);
        return out;
    }

    pub fn decodeB64Url(alloc: Allocator, input: []const u8) ![]u8 {
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const size = decoder.calcSizeForSlice(input) catch return error.InvalidKey;
        const out = try alloc.alloc(u8, size);
        errdefer alloc.free(out);
        decoder.decode(out, input) catch return error.InvalidKey;
        return out;
    }

    pub fn hydrateFromKv(self: *Vfs) !void {
        const store = self.store orelse return;
        const sid_enc = try encodeB64Url(self.alloc, self.session_id);
        defer self.alloc.free(sid_enc);
        const prefix = try std.fmt.allocPrint(self.alloc, "ws-{s}-f-", .{sid_enc});
        defer self.alloc.free(prefix);

        var cursor: ?[]u8 = null;
        defer if (cursor) |c| self.alloc.free(c);

        while (true) {
            const list_json = try fastly.kv_store.listKeysJson(self.alloc, store, prefix, cursor);
            defer self.alloc.free(list_json);

            const ListResponse = struct {
                data: []const []const u8 = &.{},
                meta: struct {
                    next_cursor: ?[]const u8 = null,
                } = .{},
            };

            const parsed = try std.json.parseFromSlice(
                ListResponse,
                self.alloc,
                list_json,
                .{ .ignore_unknown_fields = true },
            );
            defer parsed.deinit();

            for (parsed.value.data) |full_key| {
                if (!std.mem.startsWith(u8, full_key, prefix)) continue;
                const encoded_path = full_key[prefix.len..];
                if (encoded_path.len == 0) continue;
                const rel_path = decodeB64Url(self.alloc, encoded_path) catch continue;
                defer self.alloc.free(rel_path);
                if (try fastly.kv_store.get(self.alloc, store, full_key)) |bytes| {
                    errdefer self.alloc.free(bytes);
                    try self.putEntry(rel_path, bytes, false);
                    self.hydrated_count += 1;
                }
            }

            if (cursor) |c| {
                self.alloc.free(c);
                cursor = null;
            }
            if (parsed.value.meta.next_cursor) |next| {
                if (next.len == 0) break;
                cursor = try self.alloc.dupe(u8, next);
            } else {
                break;
            }
        }
    }

    pub fn putEntry(self: *Vfs, raw_path: []const u8, owned_bytes: []u8, dirty: bool) !void {
        const path = normalizePath(raw_path);
        if (self.files.getPtr(path)) |existing| {
            self.alloc.free(existing.content);
            existing.content = owned_bytes;
            existing.dirty = existing.dirty or dirty;
            existing.deleted = false;
            return;
        }
        const owned_key = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_key);
        try self.files.put(self.alloc, owned_key, .{
            .content = owned_bytes,
            .dirty = dirty,
            .deleted = false,
        });
    }

    pub fn writeFile(self: *Vfs, raw_path: []const u8, content: []const u8) !void {
        const copy = try self.alloc.dupe(u8, content);
        errdefer self.alloc.free(copy);
        try self.putEntry(raw_path, copy, true);
    }

    pub fn readFile(self: *const Vfs, raw_path: []const u8) ?[]const u8 {
        const path = normalizePath(raw_path);
        const entry = self.files.get(path) orelse return null;
        if (entry.deleted) return null;
        return entry.content;
    }

    pub fn editFile(self: *Vfs, raw_path: []const u8, old_text: []const u8, new_text: []const u8) !bool {
        const path = normalizePath(raw_path);
        const entry = self.files.getPtr(path) orelse return false;
        if (entry.deleted) return false;
        const pos = std.mem.find(u8, entry.content, old_text) orelse return false;
        const new_len = entry.content.len - old_text.len + new_text.len;
        const updated = try self.alloc.alloc(u8, new_len);
        @memcpy(updated[0..pos], entry.content[0..pos]);
        @memcpy(updated[pos .. pos + new_text.len], new_text);
        @memcpy(updated[pos + new_text.len ..], entry.content[pos + old_text.len ..]);
        self.alloc.free(entry.content);
        entry.content = updated;
        entry.dirty = true;
        return true;
    }

    pub fn globFiles(self: *const Vfs, alloc: Allocator, pattern: []const u8) ![]const []const u8 {
        var matched: std.ArrayList([]const u8) = .empty;
        errdefer matched.deinit(alloc);
        const norm_pattern = normalizePath(pattern);
        var it = self.files.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.deleted) continue;
            if (globMatch(norm_pattern, kv.key_ptr.*)) {
                try matched.append(alloc, kv.key_ptr.*);
            }
        }
        std.mem.sort([]const u8, matched.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        return matched.toOwnedSlice(alloc);
    }

    pub fn activeCount(self: *const Vfs) usize {
        var count: usize = 0;
        var it = self.files.iterator();
        while (it.next()) |kv| {
            if (!kv.value_ptr.deleted) count += 1;
        }
        return count;
    }

    pub fn formatManifest(self: *const Vfs, alloc: Allocator) ![]u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(alloc);
        var it = self.files.iterator();
        while (it.next()) |kv| {
            if (!kv.value_ptr.deleted) {
                try paths.append(alloc, kv.key_ptr.*);
            }
        }
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try out.writer.writeAll("Workspace files:\n");
        if (paths.items.len == 0) {
            try out.writer.writeAll("(empty)\n");
        } else {
            for (paths.items) |p| {
                const entry = self.files.get(p).?;
                try out.writer.print("- {s} ({d} bytes)\n", .{ p, entry.content.len });
            }
        }
        return out.toOwnedSlice();
    }

    pub fn grepFiles(
        self: *const Vfs,
        alloc: Allocator,
        pattern: []const u8,
        path_glob: ?[]const u8,
        case_insensitive: bool,
        max_matches: usize,
    ) ![]u8 {
        const cap_matches = if (max_matches == 0) @as(usize, 100) else @min(max_matches, 500);
        const max_output_bytes: usize = 32 * 1024;

        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(alloc);
        var it = self.files.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.deleted) continue;
            if (path_glob) |g| {
                if (!globMatch(normalizePath(g), kv.key_ptr.*)) continue;
            }
            try paths.append(alloc, kv.key_ptr.*);
        }
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        var matches: usize = 0;
        var truncated = false;

        outer: for (paths.items) |path| {
            const entry = self.files.get(path) orelse continue;
            var line_no: usize = 1;
            var line_it = std.mem.splitScalar(u8, entry.content, '\n');
            while (line_it.next()) |line| : (line_no += 1) {
                const matched = if (case_insensitive)
                    containsIgnoreCase(line, pattern)
                else
                    std.mem.find(u8, line, pattern) != null;
                if (!matched) continue;
                if (matches >= cap_matches or out.writer.buffered().len >= max_output_bytes) {
                    truncated = true;
                    break :outer;
                }
                const clean_line = std.mem.trimEnd(u8, line, "\r");
                try out.writer.print("{s}:{d}: {s}\n", .{ path, line_no, clean_line });
                matches += 1;
            }
        }

        if (truncated) {
            try out.writer.writeAll("...(truncated)\n");
        }
        return out.toOwnedSlice();
    }

    pub fn deleteSessionKeys(alloc: Allocator, store: fastly.KvStoreHandle, session_id: []const u8) !usize {
        const sid_enc = try encodeB64Url(alloc, session_id);
        defer alloc.free(sid_enc);
        const prefix = try std.fmt.allocPrint(alloc, "ws-{s}-", .{sid_enc});
        defer alloc.free(prefix);

        var deleted_keys = std.StringHashMapUnmanaged(void).empty;
        defer {
            var dit = deleted_keys.keyIterator();
            while (dit.next()) |k| alloc.free(k.*);
            deleted_keys.deinit(alloc);
        }

        var cursor: ?[]u8 = null;
        defer if (cursor) |c| alloc.free(c);

        while (true) {
            const list_json = try fastly.kv_store.listKeysJson(alloc, store, prefix, cursor);
            defer alloc.free(list_json);

            const ListResponse = struct {
                data: []const []const u8 = &.{},
                meta: struct {
                    next_cursor: ?[]const u8 = null,
                } = .{},
            };

            const parsed = try std.json.parseFromSlice(
                ListResponse,
                alloc,
                list_json,
                .{ .ignore_unknown_fields = true },
            );
            defer parsed.deinit();

            for (parsed.value.data) |full_key| {
                if (!std.mem.startsWith(u8, full_key, prefix)) continue;
                try fastly.kv_store.remove(store, full_key);
                if (!deleted_keys.contains(full_key)) {
                    const owned = try alloc.dupe(u8, full_key);
                    errdefer alloc.free(owned);
                    try deleted_keys.put(alloc, owned, {});
                }
            }

            if (cursor) |c| {
                alloc.free(c);
                cursor = null;
            }
            if (parsed.value.meta.next_cursor) |next| {
                if (next.len == 0) break;
                cursor = try alloc.dupe(u8, next);
            } else {
                break;
            }
        }

        const fixed_suffixes = [_][]const u8{ "journal", "checkpoint" };
        for (fixed_suffixes) |suffix| {
            const key = try std.fmt.allocPrint(alloc, "ws-{s}-{s}", .{ sid_enc, suffix });
            defer alloc.free(key);
            if (!deleted_keys.contains(key)) {
                if (try fastly.kv_store.get(alloc, store, key)) |val| {
                    alloc.free(val);
                    try fastly.kv_store.remove(store, key);
                    const owned = try alloc.dupe(u8, key);
                    errdefer alloc.free(owned);
                    try deleted_keys.put(alloc, owned, {});
                }
            }
        }

        return deleted_keys.count();
    }

    pub fn flushDirtyToKv(self: *Vfs) ![]const []const u8 {
        var written: std.ArrayList([]const u8) = .empty;
        errdefer written.deinit(self.alloc);
        const sid_enc = try encodeB64Url(self.alloc, self.session_id);
        defer self.alloc.free(sid_enc);
        var it = self.files.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (!entry.dirty) continue;
            if (self.store) |store| {
                const path_enc = try encodeB64Url(self.alloc, kv.key_ptr.*);
                defer self.alloc.free(path_enc);
                const full_key = try std.fmt.allocPrint(self.alloc, "ws-{s}-f-{s}", .{ sid_enc, path_enc });
                defer self.alloc.free(full_key);
                if (entry.deleted) {
                    try fastly.kv_store.remove(store, full_key);
                } else {
                    try fastly.kv_store.put(store, full_key, entry.content);
                    try written.append(self.alloc, kv.key_ptr.*);
                }
            } else if (!entry.deleted) {
                try written.append(self.alloc, kv.key_ptr.*);
            }
            entry.dirty = false;
            self.flushed_count += 1;
        }
        return written.toOwnedSlice(self.alloc);
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;
    if (std.mem.startsWith(u8, pattern, "**")) {
        var rest = pattern[2..];
        if (std.mem.startsWith(u8, rest, "/")) rest = rest[1..];
        if (globMatch(rest, text)) return true;
        if (text.len > 0) return globMatch(pattern, text[1..]);
        return false;
    }
    if (pattern[0] == '*') {
        if (globMatch(pattern[1..], text)) return true;
        if (text.len > 0 and text[0] != '/') return globMatch(pattern, text[1..]);
        return false;
    }
    if (text.len == 0) return false;
    if (pattern[0] == '?' and text[0] != '/') return globMatch(pattern[1..], text[1..]);
    if (pattern[0] == text[0]) return globMatch(pattern[1..], text[1..]);
    return false;
}
