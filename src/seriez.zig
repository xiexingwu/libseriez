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
    _ = self.arena_allocator.reset(.free_all);
    self.arena_allocator.deinit();
}

pub const Action = union(ActionTag) {
    /// Initial state of root node.
    none: void,
    /// Load data into node.
    load: void,
    /// Apply an array of stencil weights.
    stencil: Stencil,

    const ActionTag = enum {
        none,
        load,
        stencil,
    };

    pub const Stencil = struct {
        /// Sum weights applied to the neighbouring values.
        weights: []f64,
        position: Position,
        boundary: Boundary,
        const Boundary = enum {
            /// If a non-zero weight is outside the time series, the stencil output is nan.
            nan,
            /// If a non-zero weight is outside the time series, the ghost value is considered 0.
            zero,
            /// If a non-zero weight is outside the time series, the ghost values is the closest data value.
            flat,
            /// If a non-zero weight is outside the time series, the ghost values are x_{-i} = x_{i}.
            reflect,
            /// If a non-zero weight is outside the time series, the ghost values are x_{-i} = - x_{i}.
            rotate,
        };
        const Position = enum {
            /// The processed node is centred on the stencil.
            centre,
            /// The processed node is on the head-end (lower index) of the stencil.
            head,
            /// The processed node is on the tail-end (higher index) of the stencil.
            tail,
        };
    };

    pub const Error = error{
        InvalidParameter,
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

pub fn commonAction(seriez: *Seriez, common: enum { moving_avg }, parameter: u8) !Action {
    switch (common) {
        .moving_avg => {
            if (parameter % 2 == 0) return Action.Error.InvalidParameter;
            const weights = try seriez.arena.alloc(f64, parameter);
            const weight: f64 = 1 / @as(f64, @floatFromInt(parameter));
            @memset(weights, weight);
            const stencil: Action.Stencil = .{
                .boundary = .flat,
                .position = .centre,
                .weights = weights,
            };
            return .{ .stencil = stencil };
        },
    }
}

fn applyStencil(seriez: *Seriez, stencil: Action.Stencil) !std.ArrayList(f64) {
    // Centred stencil only makes sense if weights.len is odd
    if (stencil.position == .centre) std.debug.assert(stencil.weights.len % 2 == 1);

    const y_old = seriez.history_live.snapshot.?.y;

    // Pad old_y with ghost cells so we can apply the stencil with the same formula.
    var y_pad = try y_old.clone(seriez.arena);
    defer y_pad.deinit(seriez.arena);

    // First make space for the ghost cells, then place the array in the right location
    const weights = stencil.weights;
    const len_weights = weights.len;
    const len_items = y_old.items.len;
    try y_pad.ensureTotalCapacityPrecise(seriez.arena, len_items + len_weights - 1);
    y_pad.expandToCapacity();
    switch (stencil.position) {
        .centre => {
            y_pad.replaceRangeAssumeCapacity(len_weights / 2, len_items, y_old.items);
        },
        .head => y_pad.replaceRangeAssumeCapacity(0, len_items, y_old.items),
        .tail => y_pad.replaceRangeAssumeCapacity(len_weights, len_items, y_old.items),
    }

    // Then fill the ghost cells.
    // Layout is as below, where
    //      "|" denotes array bound
    //      "<" and ">" denote first/last cells of data
    //      "g" denotes ghost cells
    //      "y" denotes data of y_old
    // |g><---y---><g| : centre
    // |-g-><---y--->| : tail
    // |<---y---><-g-| : head
    // |<-w->| : sliding window
    switch (stencil.boundary) {
        .nan, .zero, .flat => |boundary| {
            var fill_value: f64 = switch (boundary) {
                .nan => std.math.nan(f64),
                .zero => 0,
                .flat => y_old.items[0],
                else => unreachable,
            };

            // Init ghost ptr to start location, fill half, move ptr if needed, then fill other half
            var ptr: [*]f64 = (&y_pad.items[0])[0..1];
            if (stencil.position == .tail) ptr += len_items;
            @memset(ptr[0 .. len_weights / 2], fill_value);
            if (stencil.position == .centre) ptr += len_items;
            if (boundary == .flat) fill_value = y_old.items[len_items - 1];
            @memset(ptr[len_weights / 2 .. len_weights], fill_value);
        },

        .reflect, .rotate => |boundary| {
            const fill_sign: f64 = switch (boundary) {
                .reflect => 1,
                .rotate => -1,
                else => unreachable,
            };

            // Init ghost & y pointers to each side of boundary y element, respectively.
            // Then set their travel directions
            var g_ptr: [*]f64, var y_ptr: [*]f64 = .{
                (&y_pad.items[len_weights / 2 - 1])[0..1],
                (&y_pad.items[len_weights / 2 + 1])[0..1],
            };
            var g_dir: i2 = -1;
            var y_dir: i2 = 1;

            if (stencil.position == .tail) {
                g_ptr += len_weights / 2;
                y_ptr += len_weights / 2;
            } else if (stencil.position == .head) {
                g_ptr += len_items - (len_weights / 2 - 1) + 1;
                y_ptr += len_items - (len_weights / 2 + 1) - 1;
                g_dir = 1;
                y_dir = -1;
            }

            // Fill half the ghost cells
            var i: usize = 0;
            while (i < len_weights / 2) : ({
                i += 1;
                g_ptr = increment_ptr(f64, g_ptr, g_dir);
                y_ptr = increment_ptr(f64, y_ptr, y_dir);
            }) {
                g_ptr[0] = fill_sign * y_ptr[0];
            }

            // Update ptr position & direction for centred stencil to other side.
            // Then fill remaining half.
            if (stencil.position == .centre) {
                g_ptr += len_items + (len_weights / 2 + 1) + 1;
                y_ptr += len_items - (len_weights / 2 + 1) - 1;
                g_dir, y_dir = .{ 1, -1 };
            }
            while (i < len_weights) : ({
                i += 1;
                g_ptr = increment_ptr(f64, g_ptr, g_dir);
                y_ptr = increment_ptr(f64, y_ptr, y_dir);
            }) {
                g_ptr[0] = fill_sign * y_ptr[0];
            }
        },
    }

    // Apply stencil
    const y_new = try y_old.clone(seriez.arena);
    @memset(y_new.items, 0);
    for (0..len_items) |i_new| {
        std.debug.assert(y_new.items[i_new] == 0);
        std.debug.print("{}:\n", .{i_new});
        // std.debug.print("\t {} {} {}\n", .{ y_pad.items[i_new], y_pad.items[i_new + 1], y_pad.items[i_new + 2] });
        // std.debug.print("\t {} {} {}\n", .{ weights[0], weights[1], weights[2] });
        for (0..len_weights) |i_weight| {
            var i_pad: usize = i_new + i_weight;
            switch (stencil.position) {
                .tail => {
                    i_pad += len_weights - 1;
                },
                .centre => {
                    i_pad += len_weights / 2 - 1;
                },
                .head => {},
            }
            std.debug.print("\t p{} + w{} => n{}\n", .{ i_pad, i_weight, i_new });
            y_new.items[i_new] += y_pad.items[i_pad] * weights[i_weight];
        }
    }

    // DEBUG
    for (y_new.items, 0..) |item, i| {
        std.debug.print("{}: {}\n", .{ i, item });
    }
    return y_new;
}

pub fn applyTransform(seriez: *Seriez, action: Action) !void {
    const array = switch (action) {
        .none, .load => unreachable,
        .stencil => |stencil| try seriez.applyStencil(stencil),
    };
    const data = try seriez.arena.create(Data);
    data.* = .{
        .x = null,
        .y = array,
        .type = .series,
        .stale = false,
    };

    const history_new = seriez.arena.create(History) catch {
        std.debug.print("Out of Memory trying to create new history.\n", .{});
        // TODO: shutdown gracefully
        seriez.deinit(.{ .write_history = true });
        unreachable;
    };

    history_new.* = .{
        .parent = seriez.history_live,
        .children = null,
        .action = action,
        .snapshot = data,
    };
    seriez.history_live = history_new;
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
/// Initialised with data in the root node.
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

inline fn increment_ptr(comptime T: type, ptr: [*]T, value: isize) [*]T {
    const abs_value = @abs(value);
    return if (value >= 0) ptr + abs_value else ptr - abs_value;
}
