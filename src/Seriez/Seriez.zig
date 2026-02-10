//! The application state
//! Instantiate as:
//!     const Seriez = import("seriez").Seriez;
//!     const state = try allocator.create(Seriez);
//!     state.init(...);
const std = @import("std");
const utils = @import("utils");
const History = @import("./History.zig");
const HistoryNode = @import("./HistoryNode.zig");
const act = @import("./Action.zig");
const NodeKey = History.NodeKey;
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
    /// Criteria for a valid root node:
    ///     1. Does not have a parent.
    ///     2. Has a non-stale time-series.
    RootNodeInvalid,
    /// Node isn't the root node, but has no parent.
    OrphanedNode,
    NodeNotFound,
    InvalidNode,
};

pub const Seriez = @This();

/// Initialises the app state using an arena. Any objects owned
/// are expected to use the same io and arena.
pub fn init(
    seriez: *Seriez,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    seriez.arena_allocator = .init(allocator);
    seriez.arena = seriez.arena_allocator.allocator();

    seriez.io = io;

    // Allocate memory for history nodes throughout app lifetime
    try seriez.history.init(seriez);
}

pub fn deinit(self: *Seriez, opts: struct {
    write_history: bool = false,
}) void {
    if (opts.write_history) {
        unreachable; // un-implemented
    }

    // Everything that used the arena gets freed
    _ = self.arena_allocator.reset(.free_all);
    self.arena_allocator.deinit();
}

pub fn commonAction(seriez: *Seriez, common: enum { moving_avg }, parameter: u8) !act.Action {
    switch (common) {
        .moving_avg => {
            if (parameter % 2 == 0) return act.ActionError.InvalidParameter;
            const weights = try seriez.arena.alloc(f64, parameter);
            const weight: f64 = 1 / @as(f64, @floatFromInt(parameter));
            @memset(weights, weight);
            const stencil: act.Stencil = .{
                .boundary = .flat,
                .position = .centre,
                .weights = weights,
            };
            return .{ .stencil = stencil };
        },
    }
}

/// Applies `action` on top of the currently active/live node.
pub fn applyActionLive(seriez: *Seriez, action: act.Action) !NodeKey {
    const key = try applyAction(seriez, seriez.history.live, action);
    return key;
}

/// Applies `action` on top of the node with `key`.
/// Most user-facing applications should only need to use `applyActionLive`.
pub fn applyAction(seriez: *Seriez, key: NodeKey, action: act.Action) !NodeKey {
    const node = seriez.history.all.get(key) orelse return StateError.NodeNotFound;
    const data = node.data orelse return StateError.InvalidNode;

    const y_new = try act.applyActionRaw(seriez.arena, data.y, null, action);

    const data_new: Data = .{
        .x = null,
        .y = y_new,
        .type = .series,
        .stale = false,
    };

    const node_new: HistoryNode = .{
        .parent = key,
        .children = .empty,
        .arg_partners = .empty,
        .action = action,
        .data = data_new,
    };

    // Get key to new node, set as child of current and active node in tree
    const key_new = try seriez.history.all.insertBounded(node_new);
    try node.children.append(seriez.arena, key_new);
    seriez.history.live = key_new;

    return key_new;
}

pub fn loadCsv(seriez: *Seriez, file_path: []const u8) !void {
    const root = seriez.history.all.get(seriez.history.live).?;
    // Can only load csv to root node with no existing data
    if (root.parent != null) {
        std.debug.print("Tried to load data on non-parent node.\n", .{});
        return IoError.NotRootNode;
    }
    if (root.data != null) {
        std.debug.print("Tried to loadCsv on node with existing data.\n", .{});
        return IoError.ExistingData;
    }

    const file = try std.Io.Dir.cwd().openFile(seriez.io, file_path, .{ .mode = .read_only });
    defer file.close(seriez.io);

    var read_buf: [1024]u8 = undefined;
    var file_reader = file.reader(seriez.io, &read_buf);
    const reader = &file_reader.interface;

    // Peek first line to count columns
    const columns = blk: {
        const line = try reader.peekDelimiterExclusive('\n');
        break :blk std.mem.countScalar(u8, line, ',') + 1;
    };

    if (columns > 2) {
        std.debug.print("Can only parse CSV files with 2 or fewer columns.\n", .{});
        return CsvError.TooManyColumns;
    }

    // Alloc memory and start reading csv
    const ArrayListf64 = std.ArrayList(f64);
    const arrays = try seriez.arena.alloc(ArrayListf64, columns);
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

    for (arrays) |*array| {
        array.shrinkAndFree(seriez.arena, array.items.len);
    }

    const data: Data = .{
        .x = if (columns == 1) null else arrays[0],
        .y = if (columns == 1) arrays[0] else arrays[1],
        .type = .series,
        .stale = false,
    };
    root.action = .load;
    root.data = data;
}

/// Write the data in the active node to a csv file, clobbering any existing files.
pub fn dumpCsvActive(seriez: *Seriez, file_path: []const u8) !void {
    try dumpCsv(seriez, seriez.history.live, file_path);
}

/// Write the data in a node to a csv file, clobbering any existing files.
/// The data is recomputed if necessary.
/// Zig (0.16.0) only allows comptime fmt strings, so the precision is at the discretion of this implementation.
/// Use a binary writing method if floating-point precision is important.
pub fn dumpCsv(seriez: *Seriez, key: NodeKey, file_path: []const u8) !void {
    const node = seriez.history.all.get(key) orelse return StateError.NodeNotFound;
    var data = node.data orelse try seriez.recomputeNode(key);
    if (data.stale) data = try seriez.recomputeNode(key);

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
    const writer = &file_writer.interface;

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

/// Recompute the data for the selected history node.
pub fn recomputeNode(seriez: *Seriez, key: NodeKey) !Data {
    const node = seriez.history.all.get(key) orelse return StateError.NodeNotFound;

    // Construct a slice containing all ancestors of the node, including itself
    var ancestors: std.ArrayList(NodeKey) = try .initCapacity(seriez.arena, 64);
    defer ancestors.deinit(seriez.arena);
    try ancestors.append(seriez.arena, key);

    // Walk the tree until we hit a root node
    // TODO: we can theoretically stop when we hit a non-stale node.
    //      But it's probably worth traversing the rest of the tree anyways
    //      to assert nothing in between is stale.
    {
        var k, var n = .{ key, node };
        while (n.parent) |k_p| {
            k, n = .{
                k_p,
                seriez.history.all.get(k_p) orelse return StateError.NodeNotFound,
            };
            try ancestors.append(seriez.arena, k);
        }
        // Check that we actually ended on a root node
        _ = utils.findStruct(NodeKey, seriez.history.roots.items, k) orelse
            return StateError.OrphanedNode;
        try testIsValidRootNode(n);
    }

    // Allocate 2 temp buffers for all intermediate calculations
    const k_root = ancestors.items[ancestors.items.len - 1];
    const root = seriez.history.all.get(k_root).?;
    var y_data, var y_action = .{
        try root.data.?.y.clone(seriez.arena),
        try root.data.?.y.clone(seriez.arena),
    };
    defer {
        y_data.deinit(seriez.arena);
        y_action.deinit(seriez.arena);
    }

    // Start from the root node (end of slice) and iteratively apply the next node's action
    {
        for (0..ancestors.items.len - 1) |i| {
            // Get the next node (action node)
            const i_data = ancestors.items.len - 1 - i;
            const i_action = i_data - 1;
            const k_action = ancestors.items[i_action];
            const n_action = seriez.history.all.get(k_action).?;

            // Empty out the destination buffer and compute
            y_action.shrinkRetainingCapacity(0);
            y_action = try act.applyActionRaw(
                seriez.arena,
                y_data,
                y_action,
                n_action.action,
            );

            // If the next node is a branch point or tagged node, memoize the data
            if (n_action.children.items.len > 1 or
                utils.findStruct(NodeKey, seriez.history.tagged.items, k_action) != null)
            {
                n_action.data = .{
                    .x = null,
                    .y = try y_action.clone(seriez.arena),
                    .stale = false,
                    .type = .series,
                };
            }

            y_data, y_action = .{ y_action, y_data };
        }
        const data: Data = .{
            .x = null,
            .y = y_action,
            .stale = false,
            .type = .series,
        };
        return data;
    }
}

/// Asserts the node is (read "can be") a valid root node.
/// Doesn't actually assert if it *is* a root node of the app state.
/// See returned error type for criteria of a valid root node.
fn testIsValidRootNode(root: *HistoryNode) StateError!void {
    const error_invalid = StateError.RootNodeInvalid;
    if (root.parent != null) return error_invalid;

    const data = root.data orelse return error_invalid;
    if (data.stale) return error_invalid;
    if (data.type != .series) return error_invalid;
}

pub fn loadHistory(seriez: *Seriez, file_path: []const u8) !void {
    try seriez.history.loadHistory(file_path);
}

pub fn dumpHistory(seriez: *Seriez, file_path: []const u8) !void {
    try seriez.history.dumpHistory(file_path, .{
        .truncate = true,
        .exclusive = true,
    });
}

/// Force overwrite an existing file.
/// This operation tries to be atomic by writing to a tmp file
/// and only deleting the existing file if the new write succeeds.
pub fn dumpHistoryForce(seriez: *Seriez, file_path: []const u8) !void {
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
    }) {
        if (i >= max_tmps) return IoError.MessyTempFiles;
        _ = cwd.statFile(io, name_writer.buffered(), .{}) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
    }

    const tmp_path = name_writer.buffered();

    // create and write to the tmp file.
    try seriez.history.dumpHistory(tmp_path, .{
        .truncate = true,
        .exclusive = true,
    });

    // Rename tmp file to overwrite, deleting tmp if the process fails.
    cwd.rename(tmp_path, cwd, file_path, io) catch |err| {
        _ = cwd.statFile(io, tmp_path, .{}) catch return err;
        try cwd.deleteFile(io, tmp_path);
    };
}
