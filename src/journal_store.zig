const std = @import("std");
const fx = @import("fx");
const fastly = @import("fastly.zig");

const Allocator = std.mem.Allocator;

pub const LoadedSession = struct {
    history: []fx.types.HistoryTurn = &.{},
    usage: fx.types.Usage = .{},
    cursor: fx.journal.Cursor = .{},
    generation: ?u64 = null,
    events_json_items: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *LoadedSession, alloc: Allocator) void {
        fx.types.freeHistoryTurnSlice(alloc, self.history);
        for (self.events_json_items.items) |item| alloc.free(item);
        self.events_json_items.deinit(alloc);
    }

    pub fn appendEvent(self: *LoadedSession, alloc: Allocator, event: fx.journal.Event) !void {
        var ev_writer: std.Io.Writer.Allocating = .init(alloc);
        errdefer ev_writer.deinit();
        self.cursor = try self.cursor.write(&ev_writer.writer, event);
        try self.events_json_items.append(alloc, try ev_writer.toOwnedSlice());
    }
};

pub const SaveReport = struct {
    journal_events: usize,
    checkpoint_bytes: usize,
    history_turns: usize,
    generation: ?u64,
};

pub fn dupeHistorySlice(alloc: Allocator, turns: []const fx.types.HistoryTurn) ![]fx.types.HistoryTurn {
    const out = try alloc.alloc(fx.types.HistoryTurn, turns.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |t| fx.types.freeHistoryTurn(alloc, t);
        alloc.free(out);
    }
    for (turns, 0..) |t, i| {
        out[i] = try fx.types.dupeHistoryTurn(alloc, t);
        built += 1;
    }
    return out;
}

fn encodeSessionId(alloc: Allocator, session_id: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const out = try alloc.alloc(u8, encoder.calcSize(session_id.len));
    _ = encoder.encode(out, session_id);
    return out;
}

pub fn loadSession(
    alloc: Allocator,
    store: fastly.KvStoreHandle,
    session_id: []const u8,
) !LoadedSession {
    var loaded: LoadedSession = .{};
    errdefer loaded.deinit(alloc);

    const sid_enc = try encodeSessionId(alloc, session_id);
    defer alloc.free(sid_enc);

    const journal_key = try std.fmt.allocPrint(alloc, "ws-{s}-journal", .{sid_enc});
    defer alloc.free(journal_key);

    if (try fastly.kv_store.getWithGeneration(alloc, store, journal_key)) |entry| {
        defer alloc.free(entry.value);
        loaded.generation = entry.generation;

        var folded = try fx.journal.fold(alloc, entry.value);
        defer folded.deinit(alloc);

        loaded.history = try dupeHistorySlice(alloc, folded.history);
        loaded.cursor = folded.cursor;

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), entry.value, .{});
        if (parsed == .array) {
            for (parsed.array.items) |ev| {
                var w: std.Io.Writer.Allocating = .init(alloc);
                errdefer w.deinit();
                try std.json.Stringify.value(ev, .{}, &w.writer);
                try loaded.events_json_items.append(alloc, try w.toOwnedSlice());
            }
        }
    }

    const cp_key = try std.fmt.allocPrint(alloc, "ws-{s}-checkpoint", .{sid_enc});
    defer alloc.free(cp_key);

    if (try fastly.kv_store.get(alloc, store, cp_key)) |cp_bytes| {
        defer alloc.free(cp_bytes);
        var decoded = try fx.checkpoint.decode(alloc, cp_bytes);
        defer decoded.deinit(alloc);
        loaded.usage = decoded.usage;
        if (loaded.history.len == 0 and decoded.history.len > 0) {
            loaded.history = try dupeHistorySlice(alloc, decoded.history);
        }
    }

    return loaded;
}

pub fn saveSession(
    alloc: Allocator,
    store: fastly.KvStoreHandle,
    session_id: []const u8,
    loaded: *LoadedSession,
    expected_generation_override: ?u64,
    full_history: []const fx.types.HistoryTurn,
    usage: fx.types.Usage,
    model: []const u8,
) !SaveReport {
    var array_writer: std.Io.Writer.Allocating = .init(alloc);
    defer array_writer.deinit();
    try array_writer.writer.writeByte('[');
    for (loaded.events_json_items.items, 0..) |item, i| {
        if (i > 0) try array_writer.writer.writeByte(',');
        try array_writer.writer.writeAll(item);
    }
    try array_writer.writer.writeByte(']');

    const sid_enc = try encodeSessionId(alloc, session_id);
    defer alloc.free(sid_enc);

    const journal_key = try std.fmt.allocPrint(alloc, "ws-{s}-journal", .{sid_enc});
    defer alloc.free(journal_key);

    const cas_gen = expected_generation_override orelse loaded.generation;
    const inserted = try fastly.kv_store.putIfGenerationMatch(
        store,
        journal_key,
        array_writer.writer.buffered(),
        cas_gen,
    );
    if (!inserted) return error.JournalConflict;

    const cp_bytes = try fx.checkpoint.encode(alloc, full_history, usage, .{
        .libfx_version = "fx-compute-0.1.0",
        .model = model,
    });
    defer alloc.free(cp_bytes);

    const cp_key = try std.fmt.allocPrint(alloc, "ws-{s}-checkpoint", .{sid_enc});
    defer alloc.free(cp_key);
    try fastly.kv_store.put(store, cp_key, cp_bytes);

    var new_gen: ?u64 = null;
    if (try fastly.kv_store.getWithGeneration(alloc, store, journal_key)) |entry| {
        defer alloc.free(entry.value);
        new_gen = entry.generation;
    }

    return .{
        .journal_events = loaded.events_json_items.items.len,
        .checkpoint_bytes = cp_bytes.len,
        .history_turns = full_history.len,
        .generation = new_gen,
    };
}
