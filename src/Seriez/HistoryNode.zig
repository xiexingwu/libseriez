//! The data structure for a history node
const std = @import("std");
const NodeKey = @import("./History.zig").NodeKey;
const Action = @import("./Action.zig").Action;

/// The key to the parent node. Root nodes have null parent.
parent: ?NodeKey = null,
/// Slice of keys to children nodes.
children: std.ArrayList(NodeKey) = .empty,
/// Slice of keys to nodes that reference the current node in a binary operator.
arg_partners: std.ArrayList(NodeKey) = .empty,
action: Action = .none,
data: ?Data = null,

pub const empty: HistoryNode = .{};
pub const HistoryNode = @This();

pub const Data = struct {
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

pub fn deinit(node: *HistoryNode, allocator: std.mem.Allocator) void {
    node.children.deinit(allocator);
    node.arg_partners.deinit(allocator);
    if (node.data) |*data| {
        if (data.x) |*x| x.deinit(allocator);
        data.y.deinit(allocator);
    }
}
