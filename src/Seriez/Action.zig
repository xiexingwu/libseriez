const std = @import("std");
const utils = @import("utils");

pub const Action = union(ActionTag) {
    /// Initial state of root node.
    none: void,
    /// Load data into node.
    load: void,
    /// Apply an array of stencil weights.
    stencil: Stencil,
};

pub const ActionTag = enum {
    none,
    load,
    stencil,
};

pub const Stencil = struct {
    /// Sum weights applied to the neighbouring values.
    weights: []f64,
    boundary: Boundary,
    position: Position,
    pub const Boundary = enum {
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
    pub const Position = enum {
        /// The processed node is centred on the stencil.
        centre,
        /// The processed node is on the head-end (lower index) of the stencil.
        head,
        /// The processed node is on the tail-end (higher index) of the stencil.
        tail,
    };
};

pub const ActionError = error{
    InvalidParameter,
    InvalidAction,
};

const ComputeError = error{
    InvalidAction,

    BufferNotEmpty,
    BufferSizeMismatch,
};

/// Applies `action` directly to the array `y_old`, storing it in `y_buf` if it is provided.
/// `y_buf` is checked to be empty and to have capacity equal to `y_old.items.len`.
/// The allocator is used for temporary storage that is cleaned up.
/// If `y_buf` is not provided (null), then it is allocated and *not* freed.
pub fn applyActionRaw(
    allocator: std.mem.Allocator,
    y_old: std.ArrayList(f64),
    y_buf: ?std.ArrayList(f64),
    action: Action,
) !std.ArrayList(f64) {
    var y_new = y_buf orelse blk: {
        var y = try y_old.clone(allocator);
        y.shrinkRetainingCapacity(0);
        break :blk y;
    };

    // TODO wrap applyElementWiseRaw?
    if (y_new.items.len > 0) return ComputeError.BufferNotEmpty;
    if (y_new.capacity != y_old.items.len) return ComputeError.BufferSizeMismatch;

    y_new = switch (action) {
        .none, .load => return ComputeError.InvalidAction,
        .stencil => |stencil| try applyStencilRaw(allocator, y_old, y_new, stencil),
    };

    return y_new;
}

fn applyElementWiseRaw(
    allocator: std.mem.Allocator,
    y_1: std.ArrayList(f64),
    y_2: std.ArrayList(f64),
    y_buf: std.ArrayList(f64),
    action: Action,
) !std.ArrayList(f64) {
    _ = .{ allocator, y_1, y_2, y_buf, action };
}

fn applyStencilRaw(
    allocator: std.mem.Allocator,
    y_old: std.ArrayList(f64),
    y_buf: std.ArrayList(f64),
    stencil: Stencil,
) !std.ArrayList(f64) {
    var y_new = y_buf;
    // Centred stencil only makes sense if weights.len is odd
    if (stencil.position == .centre and stencil.weights.len % 2 != 1) return ActionError.InvalidParameter;

    // Pad y_old with ghost cells so we can apply the stencil in a loop without worrying about ege cases.
    // First make space for the ghost cells, then place the array in the right location
    const weights = stencil.weights;
    const len_weights = weights.len;
    const len_items = y_old.items.len;
    var y_pad: std.ArrayList(f64) = try .initCapacity(allocator, len_items + len_weights - 1);
    defer y_pad.deinit(allocator);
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
            var ptr = y_pad.items.ptr;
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
                y_pad.items[len_weights / 2 - 1 ..].ptr,
                y_pad.items[len_weights / 2 + 1 ..].ptr,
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
                g_ptr = utils.ptrAddSigned(f64, g_ptr, g_dir);
                y_ptr = utils.ptrAddSigned(f64, y_ptr, y_dir);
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
                g_ptr = utils.ptrAddSigned(f64, g_ptr, g_dir);
                y_ptr = utils.ptrAddSigned(f64, y_ptr, y_dir);
            }) {
                g_ptr[0] = fill_sign * y_ptr[0];
            }
        },
    }

    // Apply stencil
    _ = y_new.addManyAsSliceAssumeCapacity(len_items);
    @memset(y_new.items, 0);
    for (0..len_items) |i_new| {
        std.debug.assert(y_new.items[i_new] == 0);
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
            y_new.items[i_new] += y_pad.items[i_pad] * weights[i_weight];
        }
    }

    return y_new;
}

test applyActionRaw {
    const alloc = std.testing.allocator;
    var test_array = [_]f64{ 3, 5, 7, 9, 11 };
    var weights = [_]f64{ 0.333, 0.333, 0.333 };
    const expected = struct {
        const mov_avg = struct {
            const centre_zero = [_]f64{ 2.67, 5, 7, 9, 6.67 };
        };
    };

    // Setup ArrayLists
    var y_in = std.ArrayList(f64).initBuffer(&test_array);
    y_in.items.len = test_array.len;

    var test_array_out: @TypeOf(test_array) = undefined;
    var y_out = std.ArrayList(f64).initBuffer(&test_array_out);

    // 1. moving avg with 0 boundaries
    y_out = try applyActionRaw(alloc, y_in, y_out, .{ .stencil = .{
        .position = .centre,
        .boundary = .zero,
        .weights = &weights,
    } });
    const tolerance = 0.01;
    try expectApproxEqualRelSlices(
        f64,
        &expected.mov_avg.centre_zero,
        y_out.items,
        tolerance,
    );

    // 1.b. expect error if y_out is given and not empty
    try std.testing.expectError(
        ComputeError.BufferNotEmpty,
        applyActionRaw(alloc, y_in, y_out, .{ .stencil = .{
            .position = .centre,
            .boundary = .zero,
            .weights = &weights,
        } }),
    );

    // 1.c. expect error if y_out is empty but capacity is larger than necessary.
    var y_large: std.ArrayList(f64) = try .initCapacity(alloc, test_array.len + 1);
    defer y_large.deinit(alloc);
    try std.testing.expectError(
        ComputeError.BufferSizeMismatch,
        applyActionRaw(alloc, y_in, y_large, .{ .stencil = .{
            .position = .centre,
            .boundary = .zero,
            .weights = &weights,
        } }),
    );
}

fn expectApproxEqualRelSlices(
    comptime T: type,
    expected: []const T,
    actual: []const T,
    tolerance: anytype,
) !void {
    if (expected.len != actual.len) return error.TestExpectedEqual;
    for (expected, actual) |e, a| {
        try std.testing.expectApproxEqRel(e, a, tolerance);
    }
}
