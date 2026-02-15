//! The application state
//! Instantiate as:
//!     const Seriez = import("seriez").Seriez;
//!     const state = try allocator.create(Seriez);
//!     state.init(...);
const std = @import("std");
const utils = @import("utils");
const log = utils.log;
const History = @import("./History.zig");
const HistoryNode = @import("./HistoryNode.zig");
const act = @import("./Action.zig");
pub const NodeKey = History.NodeKey;
const Data = HistoryNode.Data;

arena_allocator: std.heap.ArenaAllocator,
arena: std.mem.Allocator,
io: std.Io,

history: History,

const IoError = error{
    /// Cannot input onto a non-root node.
    NotRootNode,
    ExistingData,
    MessyTempFiles,
    FileNameTooLong,
};

const CsvError = error{
    TooManyColumns,
    InconsistentColumns,
};

const StateError = error{
    NodeNotFound,
    InvalidNode,
};

pub const Seriez = @This();

/// Convenience function to generate common actions
const MovingAvgOpts = struct {
    boundary: act.Stencil.Boundary = .flat,
    position: act.Stencil.Position = .centre,
    length: usize,
};

pub fn commonAction(seriez: *Seriez, action_opts: union(enum) {
    moving_avg: MovingAvgOpts,
}) !act.Action {
    switch (action_opts) {
        .moving_avg => |opts| {
            if (opts.length == 0) return act.ActionError.InvalidParameter;
            const weights = try seriez.arena.alloc(f64, opts.length);
            const weight: f64 = 1 / @as(f64, @floatFromInt(opts.length));
            @memset(weights, weight);
            const stencil: act.Stencil = .{
                .boundary = opts.boundary,
                .position = opts.position,
                .weights = weights,
            };
            return .{ .stencil = stencil };
        },
    }
}

/// Initialises the app state using an arena. Any objects owned
/// are expected to use the same io and arena.
pub fn init(
    seriez: *Seriez,
    io: std.Io,
    allocator: std.mem.Allocator,
    opts: struct {
        log_prefix: []const u8 = "out/",
        log_file: []const u8 = "seriez.log",
    },
) !void {
    seriez.arena_allocator = .init(allocator);
    seriez.arena = seriez.arena_allocator.allocator();

    seriez.io = io;

    // Allocate memory for history nodes throughout app lifetime
    try seriez.history.init(seriez.arena);

    try log.init(io, .{
        .prefix = opts.log_prefix,
        .sub_path = opts.log_file,
    });
}

pub fn deinit(seriez: *Seriez, opts: struct {
    write_history: bool = false,
}) void {
    if (opts.write_history) {
        unreachable; // un-implemented
    }

    log.deinit(seriez.io);
    seriez.history.deinit();

    // Everything that used the arena gets freed
    _ = seriez.arena_allocator.reset(.free_all);
    seriez.arena_allocator.deinit();
}

/// Applies `action` on top of the currently active/live node to generate a new node.
/// Only computes if the active node has fresh data.
pub fn applyActionActive(seriez: *Seriez, action: act.Action) !NodeKey {
    const new = try applyAction(seriez, seriez.history.live, action);
    return new;
}

/// Applies `action` to the `parent` node generate a new node.
/// Only computes if `parent` has fresh data.
/// Most user-facing applications should only need to use `applyActionLive`.
pub fn applyAction(seriez: *Seriez, parent: NodeKey, action: act.Action) !NodeKey {
    const node = seriez.history.all.get(parent) orelse return StateError.NodeNotFound;

    const data: ?Data = if (node.data) |data| blk: {
        const y_new = try act.applyActionRaw(seriez.arena, data.y, null, action);

        break :blk .{
            .x = null,
            .y = y_new,
            .type = .series,
            .stale = false,
        };
    } else null;

    const node_new: HistoryNode = .{ .parent = parent, .action = action, .data = data };

    // Get key to new node, set as child of current and active node in tree
    const key_new = try seriez.history.all.insertBounded(node_new);
    try node.children.append(seriez.arena, key_new);
    seriez.history.live = key_new;

    return key_new;
}

/// loadCsvFile onto the active node
pub fn loadCsvFileActive(seriez: *Seriez, file_path: []const u8) !void {
    try seriez.loadCsvFile(seriez.history.live, file_path);
}

/// loadCsv from file_path contents
pub fn loadCsvFile(seriez: *Seriez, key: NodeKey, file_path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(seriez.io, file_path, .{ .mode = .read_only });
    defer file.close(seriez.io);

    var read_buf: [1024]u8 = undefined;
    var file_reader = file.reader(seriez.io, &read_buf);

    try seriez.loadCsv(key, &file_reader.interface);
}

/// loadCsv onto thea active node
pub fn loadCsvActive(seriez: *Seriez, reader: *std.Io.Reader) !void {
    try seriez.loadCsv(seriez.history.live, reader);
}

/// Loads csv data from the reader contents onto an empty root node
pub fn loadCsv(seriez: *Seriez, root: NodeKey, reader: *std.Io.Reader) !void {
    const node = seriez.history.all.get(root) orelse return StateError.NodeNotFound;
    // Can only load csv to root node with no existing data
    if (utils.findStruct(NodeKey, seriez.history.roots.items, root) == null) {
        log.err("Tried to load data on non-root node.\n", .{});
        return IoError.NotRootNode;
    }
    std.debug.assert(node.parent == null);
    if (node.data != null) {
        log.err("Tried to loadCsv on node with existing data.\n", .{});
        return IoError.ExistingData;
    }

    // Peek first line to count columns
    const columns = blk: {
        const line = try reader.peekDelimiterExclusive('\n');
        break :blk std.mem.countScalar(u8, line, ',') + 1;
    };

    if (columns > 2) {
        log.err("Can only parse CSV files with 2 or fewer columns.\n", .{});
        return CsvError.TooManyColumns;
    }

    // Alloc arrays for each column and start reading csv
    const arrays = try seriez.arena.alloc(std.ArrayList(f64), columns);
    for (arrays) |*array| {
        array.* = try .initCapacity(seriez.arena, 1024);
    }

    while (reader.takeDelimiter('\n')) |line_maybe| {
        const line = line_maybe orelse break;

        if (columns - 1 != std.mem.countScalar(u8, line, ','))
            return CsvError.InconsistentColumns;

        var line_reader: std.Io.Reader = .fixed(line);
        var col: usize = 0;
        while (try line_reader.takeDelimiter(',')) |float_str| : (col += 1) {
            const val = try std.fmt.parseFloat(f64, float_str);

            var array = &arrays[col];
            if (array.items.len == array.capacity) {
                try array.ensureTotalCapacity(seriez.arena, array.capacity + 1);
            }

            array.appendAssumeCapacity(val);
        }
    } else |err| {
        switch (err) {
            error.StreamTooLong => return err,
            error.ReadFailed => return err,
        }
    }

    // Once we finish reading we can tighten up the memory allocation
    for (arrays) |*array| {
        array.shrinkAndFree(seriez.arena, array.items.len);
    }

    // Attach the data to the node, triggering updates downstream
    const data: Data = .{
        .x = if (columns == 1) null else arrays[0],
        .y = if (columns == 1) arrays[0] else arrays[1],
        .type = .series,
        .stale = false,
    };
    node.action = .load;
    node.data = data;
}

/// dumpCsvFile for node `key`.
/// Clobbers existing files.
pub fn dumpCsvFile(seriez: *Seriez, key: NodeKey, file_path: []const u8) !void {
    var write_buf: [1024]u8 = undefined;
    var file = try std.Io.Dir.cwd().createFile(
        seriez.io,
        file_path,
        .{
            .truncate = true,
        },
    );
    defer file.close(seriez.io);

    var file_writer = file.writer(seriez.io, &write_buf);
    try dumpCsv(seriez, key, &file_writer.interface);
}

/// dumpCsvFile for the active node
pub fn dumpCsvFileActive(seriez: *Seriez, file_path: []const u8) !void {
    try dumpCsvFile(seriez, seriez.history.live, file_path);
}

/// dumpCsv for the active node
pub fn dumpCsvActive(seriez: *Seriez, writer: *std.Io.Writer) !void {
    try dumpCsv(seriez, seriez.history.live, writer);
}

/// Write the data in a node to a csv file, clobbering any existing files.
/// The data is recomputed if necessary.
/// Zig (0.16.0-dev) only allows comptime fmt strings, so the precision is at the discretion of this implementation.
/// Use a binary writing method if floating-point precision is important.
pub fn dumpCsv(seriez: *Seriez, key: NodeKey, writer: *std.Io.Writer) !void {
    const node = seriez.history.all.get(key) orelse return StateError.NodeNotFound;
    _ = try seriez.materialiseNode(key);
    const data = node.data.?;

    // Zig 0.16.0 only allows comptime-known format strings.
    // Current discretion is scientific notation with 4 sig-figs
    const fmt = "{d:.3}";
    for (data.y.items, 0..) |y, row| {
        if (data.x) |x_arr| {
            const x = x_arr.items[row];
            try writer.print(fmt ++ ",", .{x});
        }
        try writer.print(fmt ++ "\n", .{y});
    }

    try writer.flush();
}

/// Refresh all nodes downstream of active key. Can be slow/costly if many nodes are affected.
/// Useful after data loads and rebases.
pub fn refreshDownstreamActive(seriez: *Seriez) !History.RefreshStats {
    return try seriez.refreshDownstream(seriez.history.live);
}

/// Refresh all nodes downstream of `key`. Can be slow/costly if many nodes are affected.
/// Useful after data loads and rebases.
pub fn refreshDownstream(seriez: *Seriez, key: NodeKey) !History.RefreshStats {
    return try seriez.history.refreshDownstream(key);
}

/// Materialise active node
pub fn materialiseNodeActive(seriez: *Seriez) !History.RefreshStats {
    return try seriez.materialiseNode(seriez.history.live);
}

/// Materialise a node. Can be used to selectivly compute parts of a stale history.
pub fn materialiseNode(seriez: *Seriez, key: NodeKey) !History.RefreshStats {
    return try seriez.history.materialiseNode(key);
}

/// Generates a new root node, sets it as the actve node, and finally returns its key.
pub fn newRoot(seriez: *Seriez) !NodeKey {
    const node: HistoryNode = .{};
    const key = try seriez.history.all.insertBounded(node);
    try seriez.history.roots.append(seriez.arena, key);
    seriez.history.live = key;
    return key;
}

/// Loads the state in a saved history file. Requires a clean history state.
pub fn loadHistoryFile(seriez: *Seriez, file_path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(seriez.io, file_path, .{ .mode = .read_only });
    defer file.close(seriez.io);

    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(seriez.io, &read_buf);

    try seriez.history.loadHistory(&file_reader.interface);
}

/// Loads the state in a saved history file. Will delete the current history state.
pub fn loadHistoryFileForce(seriez: *Seriez, file_path: []const u8) !void {
    seriez.history.clearState();
    try seriez.loadHistoryFile(file_path);
}

/// Dumps the History into a file
/// TODO: Should probably refactor into utils or let application handle. Outside of scope for Seriez.
pub fn dumpHistoryFile(seriez: *Seriez, file_path: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(
        seriez.io,
        file_path,
        .{ .truncate = true, .exclusive = true },
    );
    defer file.close(seriez.io);

    var file_buf: [1024]u8 = undefined;
    var file_writer = file.writer(seriez.io, &file_buf);
    const writer = &file_writer.interface;

    try seriez.dumpHistory(writer);
}

/// Dumps the History
pub fn dumpHistory(seriez: *Seriez, writer: *std.Io.Writer) !void {
    try seriez.history.dumpHistory(writer);
}

/// Force overwrite an existing file.
/// This operation tries to be atomic by writing to a tmp file
/// and only deleting the existing file if the new write succeeds.
/// TODO: Should probably refactor into utils or let application handle. Outside of scope for Seriez.
pub fn dumpHistoryFileForce(seriez: *Seriez, file_path: []const u8) !void {
    const io = seriez.io;
    const cwd = std.Io.Dir.cwd();

    // Add .tmp to file name up to a limit
    var name_buf: [128]u8 = undefined;
    var name_writer: std.Io.Writer = .fixed(&name_buf);
    name_writer.writeAll(file_path) catch |err| switch (err) {
        error.WriteFailed => return IoError.FileNameTooLong,
    };
    const max_tmps = 5;
    var i: u8 = 0;
    while (true) : ({
        name_writer.writeAll(".tmp") catch |err| switch (err) {
            error.WriteFailed => return IoError.FileNameTooLong,
        };
        i += 1;
        if (i >= 10000) unreachable;
    }) {
        if (i >= max_tmps) return IoError.MessyTempFiles;
        _ = cwd.statFile(io, name_writer.buffered(), .{}) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
    }
    const tmp_path = name_writer.buffered();

    // create and write to the tmp file.
    try seriez.dumpHistoryFile(tmp_path);

    // Rename tmp file to overwrite, deleting tmp if the process fails.
    cwd.rename(tmp_path, cwd, file_path, io) catch |err| {
        _ = cwd.statFile(io, tmp_path, .{}) catch return err;
        try cwd.deleteFile(io, tmp_path);
    };
}

/// Set the active node as the `n`th root node.
pub fn setActiveRoot(seriez: *Seriez, n: usize) !NodeKey {
    const history = &seriez.history;
    const roots = history.roots;
    if (n >= roots.len) return StateError.NodeNotFound;
    history.live = history.roots[n];
    return history.live;
}

/// Set the active node as the `n`th child of the current active node.
pub fn setActiveChild(seriez: *Seriez, n: usize) !NodeKey {
    const history = &seriez.history;
    const node = history.all.get(history.live).?;
    if (n >= node.children.items.len) return StateError.NodeNotFound;
    history.live = node.children.items[n];
    return history.live;
}

/// Set the active node as the prev/next sibling of the current active node.
pub fn setActiveSibling(
    seriez: *Seriez,
    opts: struct {
        dir: enum { next, prev } = .next,
        wrap: bool = true,
    },
) !NodeKey {
    const history = &seriez.history;
    const node = history.all.get(history.live).?;
    const siblings = if (node.parent) |parent|
        history.all.get(parent).?.children.items
    else
        history.roots.items;

    const i = utils.findStruct(NodeKey, siblings, history.live);

    // Handle start/end without wrap
    const is_start = i == 0 and opts.dir == .prev;
    const is_end = i == siblings.len and opts.dir == .next;
    if (!opts.wrap and (is_start or is_end)) return history.live;

    const sibling = switch (opts.dir) {
        .next => siblings[i + i],
        .prev => siblings[i - 1],
    };

    history.live = sibling;
    return history.live;
}

/// Set the active node as the ancestor of the current active node, skipping `skip` generations.
/// `skip = 0` is the direct parent.
/// Errors if a root node gets skipped.
pub fn setActiveAncestor(seriez: *Seriez, skip: usize) !NodeKey {
    const history = &seriez.history;
    var node = history.all.get(history.live).?;
    var parent = node.parent;

    for (0..skip) |_| {
        if (parent == null) return StateError.NodeNotFound;
        node = history.all.get(parent).?;
        parent = node.parent;
    }

    history.live = parent;
    return history.live;
}
