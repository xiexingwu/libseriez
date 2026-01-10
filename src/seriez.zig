//! The application state
//! Instantiate as:
//!     const state = try allocator.create(Seriez);
//!     state.init(...);
const std = @import("std");
const Allocator = std.mem.Allocator;

arena_allocator: std.heap.ArenaAllocator,
arena: std.mem.Allocator,
io: std.Io,

/// The root node of the History tree
history_root: *History,
/// The active node in the History tree
history_live: *History,
/// Slice of History nodes marked by the user
history_marks: std.ArrayList(*History),

const IoError = error{
    /// Cannot input onto a non-root node.
    NotRootNode,
    ExistingData,
};

const CsvError = error{
    TooManyColumns,
    InconsistentColumns,
};

const ComputeError = error{
    HistoryTooLong,
};

const StateError = error{
    /// Criteria for a valid root node:
    ///     1. Does not have a parent.
    ///     2. Has a non-stale time-series.
    RootNodeInvalid,
    /// Node isn't the root node, but has no parent.
    OrphanedNode,
};

pub const Seriez = @This();

pub fn init(
    self: *Seriez,
    io: std.Io,
    allocator: Allocator,
) !void {
    self.arena_allocator = std.heap.ArenaAllocator.init(allocator);
    self.arena = self.arena_allocator.allocator();

    self.io = io;

    self.history_root = self.arena.create(History) catch |err| {
        std.debug.print("Out of Memory trying to initialise History.", .{});
        return err;
    };
    self.history_root.* = .{
        .parent = null,
        .children = null,
        .action = .none,
        .snapshot = null,
    };
    self.history_live = self.history_root;
}

pub fn deinit(self: *Seriez, opts: struct {
    write_history: bool = false,
}) void {
    if (opts.write_history) {
        unreachable;
    }
    self.arena_allocator.reset(.{.free_all});
    self.arena_allocator.deinit();
}

const Action = union(ActionTag) {
    /// Initial state of root node
    none: void,
    /// Load data into node
    load: void,
    /// Apply an odd-length array of stencil weights, centred on the node to be processed.
    stencil: []f64,

    const ActionTag = enum {
        none,
        load,
        stencil,
    };

    pub fn applyToData(action: Action, data: *Data) void {
        _ = action;
        _ = data;
        return;
    }
};

const History = struct {
    parent: ?*History,
    children: ?[]History,
    action: Action,
    snapshot: ?*Data,
};

const Data = struct {
    x: ?std.ArrayList(f64),
    y: std.ArrayList(f64),
    type: DataType,
    /// Data might be stale if the history node gets rebased or upstream gets recomputed.
    stale: bool = true,

    const DataType = enum {
        /// Standard time series. If x is not null, assert x.len == y.len
        series,
        /// Histogram. x must not be null. Either:
        ///     1. x.len == y.len + 1, in which case x describes the bin edges, or
        ///     2. x.len == y.len - 1, in which case the bin edge extremes are assumed to be -/+ infinity
        histogram,
    };
};

pub fn applyTransform(self: *Seriez, action: Action) void {
    switch (action) {
        .none => unreachable,
        .stencil => {},
    }

    const history_new = self.arena.create(History) catch {
        std.debug.print("Out of Memory trying to create new history.\n", .{});
        // TODO: shutdown gracefully
        self.deinit(.{ .write_history = true });
        unreachable;
    };

    history_new.* = .{
        .parent = self.history_live,
        .children = null,
        .action = action,
    };
    self.history_live = history_new;
}

pub fn loadCsv(seriez: *Seriez, file_path: []const u8) !void {
    const history = seriez.history_live;
    // Can only load csv to root node with no existing data
    if (history.parent != null) {
        std.debug.print("Tried to load data on non-parent node.\n", .{});
        return IoError.NotRootNode;
    }
    if (history.snapshot != null) {
        std.debug.print("Tried to loadCsv on node with existing data.\n", .{});
        return IoError.ExistingData;
    }

    const file = try std.Io.Dir.cwd().openFile(seriez.io, file_path, .{ .mode = .read_only });
    defer file.close(seriez.io);

    // TODO: this doesn't need to be a buffered reader. Can stream directly to a writer
    var io_buf: [1024]u8 = undefined;
    var file_reader = file.reader(seriez.io, &io_buf);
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

    const data = try seriez.arena.create(Data);
    data.* = .{
        .x = if (columns == 1) null else arrays[0],
        .y = if (columns == 1) arrays[0] else arrays[1],
        .type = .series,
        .stale = false,
    };
    history.action = .load;
    history.snapshot = data;
}

/// Write the data in the active node to a csv file, clobbering any existing files.
pub fn dumpCsvActive(seriez: *Seriez, file_path: []const u8) !void {
    try dumpCsv(seriez, seriez.history_live, file_path);
}

/// Write the data in a node to a csv file, clobbering any existing files.
/// The data is recomputed if necessary.
/// Zig (0.16.0) only allows comptime fmt strings, so the precision is at the discretion of this implementation.
/// Use a binary writing method if floating-point precision is important.
pub fn dumpCsv(seriez: *Seriez, history: *History, file_path: []const u8) !void {
    if (history.snapshot == null or history.snapshot.?.stale)
        try seriez.recompute(history);
    const data = history.snapshot.?;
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

        try writer.flush();
    }
}

/// Recompute the data for the selected history node.
pub fn recompute(seriez: *Seriez, history: *History) !void {
    // Construct a slice containing all ancestors of the node
    var ancestors_buf: [1024]*History = undefined;
    var ancestors: std.ArrayList(*History) = .initBuffer(&ancestors_buf);

    var history_ptr = history;
    while (history_ptr.parent) |parent| : (history_ptr = parent) {
        ancestors.appendBounded(parent) catch return ComputeError.HistoryTooLong;
    }
    {
        const root = ancestors.items[ancestors.items.len];
        if (root != seriez.history_root) return StateError.OrphanedNode;
        try testIsValidRootNode(root);
    }

    // Start from the root node (end of slice) and iteratively apply actions
    if (history.snapshot == null) {
        history.snapshot = try seriez.createDataFromRoot();
    }
    const data = history.snapshot.?;
    for (0..ancestors.items.len) |i| {
        const ancestor = ancestors.items[ancestors.items.len - i];
        ancestor.action.applyToData(data);
    }
    data.stale = false;
}

/// Create a new Data object that can be attached to a history node.
/// Requires the root node to already have data loaded.
/// Initialized with data in the root node.
pub fn createDataFromRoot(seriez: *Seriez) !*Data {
    const root = seriez.history_root;
    try testIsValidRootNode(root);
    const data_root = root.snapshot.?;

    const data_new = try seriez.arena.create(Data);
    data_new.* = .{
        .x = if (data_root.x) |x| try x.clone(seriez.arena) else null,
        .y = try data_root.y.clone(seriez.arena),
        .type = data_root.type,
    };

    return data_new;
}

/// Asserts the node is a valid root node.
/// Doesn't actually assert if it *is* the root node of the app state.
/// See returned error type for criteria of a valid root node.
fn testIsValidRootNode(root: *History) StateError!void {
    const error_invalid = StateError.RootNodeInvalid;
    if (root.parent != null) return error_invalid;

    const data = root.snapshot orelse return error_invalid;
    if (data.stale) return error_invalid;
    if (data.type != .series) return error_invalid;
}
