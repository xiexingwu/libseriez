//!     const History = import("./History.zig").History;
//!     const history = try allocator.create(History);
//!     history.init(...);
const std = @import("std");
const utils = @import("utils");
const log = utils.log;
const SlotMapNode = utils.SlotMap(HistoryNode);
const act = @import("./Action.zig");

const Seriez = @import("./Seriez.zig");
const HistoryNode = @import("./HistoryNode.zig");

pub const NodeKey = SlotMapNode.Key;

/// Use the arena/io from the containing app state.
seriez: *Seriez,

all: SlotMapNode,
live: NodeKey,
roots: std.ArrayList(NodeKey),
tagged: std.AutoHashMap(NodeKey, []u8),

pub const History = @This();

const Tagged = struct {
    key: SlotMapNode.Key,
    name: []u8,
};

pub const RefreshStats = struct {
    /// Number of nodes that need to be recomputed.
    /// Actual is less if a materialised upstream node is not stale.
    planned: usize = 0,
    /// Number of nodes not computed due to already fresh data.
    skipped: usize = 0,
    /// Number of nodes materialised for future reference.
    materialised: usize = 0,
};

const HistoryError = error{
    ExpiredKey,
    NoFreshData,
};

const HistoryFileError = error{
    NotEnoughNodes,
    ExceededMaxNodes,
    InvalidAction,
    InvalidStencil,
    InvalidParent,
    NoRootNode,
    /// Line should have ended, but there's more characters.
    UnexpectedField,
    /// File should have ended, but there's more lines.
    UnexpectedLines,
    UnexpectedEndOfLine,
    UnexpectedEndOfFile,
    HistoryNotEmpty,
};

pub fn init(history: *History, seriez: *Seriez) !void {
    const max_history = 512;
    history.seriez = seriez;

    const arena = seriez.arena;

    history.all = try .initCapacity(arena, max_history);
    history.roots = try .initCapacity(arena, 1);
    history.tagged = .init(arena);

    const key_root = try history.all.insertBounded(.empty);
    history.roots.appendAssumeCapacity(key_root);
    history.live = key_root;
}

/// Returns a slice of NodeKeys by walking upstream or downstream of the node with `key`.
/// Resulting slice is sorted so that parent nodes will have lower indices.
pub fn walkNode(
    history: *History,
    key: NodeKey,
    opts: struct { direction: enum { upstream, downstream } = .upstream },
) ![]NodeKey {
    if (history.all.get(key) == null) return HistoryError.ExpiredKey;
    switch (opts.direction) {
        .upstream => {
            const nodes = try history.walkUpstream(key);
            std.mem.reverse(NodeKey, nodes);
            return nodes;
        },
        .downstream => return history.walkDownstream(key),
    }
}

/// Walks upstream from node `start` to node `until`.
/// If `until` is null, end at a root node.
/// Asserts `start` is valid.
/// Asserts `until` is an ancestor of `start`.
/// Returns a slice of the keys of nodes walked.
/// Resulting slice is sorted so that parent nodes will have lower indices.
fn walkUpstreamUntil(
    history: *History,
    start: NodeKey,
    until: ?NodeKey,
) ![]NodeKey {
    const arena = history.seriez.arena;
    var ancestors: std.ArrayList(NodeKey) = try .initCapacity(arena, 64);
    try ancestors.append(arena, start);

    // Walk the tree until the parent is `until` or a root node
    var key: ?NodeKey = start;
    var node = history.all.get(key.?).?;
    while (if (until) |parent| !std.meta.eql(node.parent, parent) else node.parent != null) : ({
        key = node.parent;
        node = history.all.get(key.?).?;
    }) {
        try ancestors.append(arena, key.?);

        if (until) |key_until| {
            // Shouldn't be hitting a root node if given a non-root `until`
            if (history.testIsValidRootNode(key_until)) |_| {
                std.debug.assert(key != null);
            } else |_| {}
        } else if (key == null) {
            // If the node doesn't have a parent, it better be a root node
            try history.testIsValidRootNode(start);
        }
    }

    // Check that we actually ended on a root node
    return ancestors.toOwnedSlice(arena);
}

/// Walks upstream from node `key` to a root node. Returns a slice of the keys of nodes walked.
/// Resulting slice is sorted so that parent nodes will have lower indices.
fn walkUpstream(history: *History, key: NodeKey) ![]NodeKey {
    return try history.walkUpstreamUntil(key, null);
}

/// Walks downstream from node `key` until a leaf node. Returns a slice of the keys of nodes walked.
/// Resulting slice is sorted so that parent nodes will have lower indices.
fn walkDownstream(history: *History, key: NodeKey) ![]NodeKey {
    const arena = history.seriez.arena;

    // Construct a stack containing unprocessed child nodes
    var stack: std.ArrayList(NodeKey) = try .initCapacity(arena, 64);
    defer stack.deinit(arena);
    try stack.append(arena, key);

    // Construct an array to hold all descendents of the node
    var descendents: std.ArrayList(NodeKey) = try .initCapacity(arena, 64);

    // DFS is an implementation detail.
    while (stack.pop()) |k| {
        try descendents.append(arena, k);
        const node = history.all.get(k) orelse return HistoryError.ExpiredKey;
        const children = node.children.items;
        try stack.appendSlice(arena, children);
    }

    return descendents.toOwnedSlice(arena);
}

/// Dump history file.
/// Text schema:
/// Line 1: N (number of nodes)
/// Line 2 - N+1: Each line describes a node
///     <parent_index>,<action_tag_enum>
/// Line N+2 - 2N+1: Each line describes the action payload
///     case load:
///         empty line
///     case stencil: precision of weights is at the discretion of the implementation
///         <boundary_enum>,<position_enum>,[weights_csv]
pub fn dumpHistory(
    history: *History,
    writer: *std.Io.Writer,
) !void {
    // Header
    const version = 0;
    const nodes_map = history.all;
    try writer.print("{d},{d}\n", .{ nodes_map.size, version });

    // Use a map to re-index nodes so the indices are continuous
    var index_map: std.AutoHashMap(NodeKey, usize) = .init(history.seriez.arena);
    defer index_map.deinit();
    var key_iter = nodes_map.keyIterator();
    {
        var i: usize = 0;
        while (key_iter.next()) |key| : (i += 1) {
            try index_map.put(key, i);
        }
        std.debug.assert(i == history.all.size);
    }

    // Reset iterator and write node graph
    key_iter.reset();
    while (key_iter.next()) |key| {
        const node = nodes_map.get(key).?;
        try writer.print(
            "{[parent]d},{[tag]s}\n",
            .{
                .parent = index_map.get(node.parent orelse key).?, // Root nodes are serialised as their own parent
                .tag = @tagName(node.action),
            },
        );
    }

    // Reset iterator and write node actions
    key_iter.reset();
    while (key_iter.next()) |key| {
        const node = nodes_map.get(key).?;
        const action = node.action;
        switch (action) {
            .none, .load => try writer.writeAll("\n"),
            .stencil => |stencil| {
                try writer.print(
                    "{[b]s},{[p]s},",
                    .{
                        .b = @tagName(stencil.boundary),
                        .p = @tagName(stencil.position),
                    },
                );
                try writer.writeAll("[");
                for (stencil.weights, 1..) |w, i| {
                    try writer.print("{d:.5}", .{w});
                    if (i < stencil.weights.len) try writer.writeAll(",");
                }
                try writer.writeAll("]\n");
            },
        }
    }

    try writer.flush();
}

/// Load history file.
/// See `dumpHistory` for schema.
pub fn loadHistoryFile(history: *History, file_path: []const u8) !void {
    // Check history is clean and reset state
    if (history.all.size != 1) return HistoryFileError.HistoryNotEmpty;
    const root = history.all.get(history.live) orelse return HistoryFileError.HistoryNotEmpty;
    if (root.action != .none) return HistoryFileError.HistoryNotEmpty;
    history.reset();

    const file = try std.Io.Dir.cwd().openFile(history.seriez.io, file_path, .{ .mode = .read_only });
    defer file.close(history.seriez.io);

    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(history.seriez.io, &read_buf);
    const f_reader = &file_reader.interface;

    // Read header
    var total_nodes: usize = 0;
    const max_nodes = 1024;
    {
        const line = try f_reader.takeDelimiter('\n') orelse return HistoryFileError.UnexpectedEndOfFile;
        var line_reader: std.Io.Reader = .fixed(line);

        const n_nodes_str = try line_reader.takeDelimiter(',') orelse return HistoryFileError.UnexpectedEndOfLine;
        const vers_str = try line_reader.takeDelimiter(',') orelse return HistoryFileError.UnexpectedEndOfLine;
        if (line_reader.seek != line.len) return HistoryFileError.UnexpectedField;

        total_nodes = try std.fmt.parseInt(@TypeOf(total_nodes), n_nodes_str, 10);
        _ = vers_str;

        if (total_nodes < 1) return HistoryFileError.NotEnoughNodes;
        if (total_nodes > max_nodes) return HistoryFileError.ExceededMaxNodes;
    }

    // Read node relations
    // We store the node graph in a simpler format, and reconstruct properly once we're ready.
    const SimpleNode = struct { parent_index: usize, action_tag: act.ActionTag, action: act.Action, key: History.NodeKey };
    var snodes_buf: [max_nodes]SimpleNode = undefined;
    var snodes: std.ArrayList(SimpleNode) = .initBuffer(&snodes_buf);
    for (0..total_nodes) |_| {
        const line = try f_reader.takeDelimiter('\n') orelse return HistoryFileError.UnexpectedEndOfFile;
        var line_reader: std.Io.Reader = .fixed(line);

        const parent_index_str = try line_reader.takeDelimiter(',') orelse return HistoryFileError.UnexpectedEndOfLine;
        const action_str = try line_reader.takeDelimiter(',') orelse return HistoryFileError.UnexpectedEndOfLine;
        if (line_reader.seek != line.len) return HistoryFileError.UnexpectedField;

        const parent_index = try std.fmt.parseInt(usize, parent_index_str, 10);
        if (parent_index >= total_nodes) return HistoryFileError.InvalidParent;
        const action_tag = utils.enumFromString(act.ActionTag, action_str) catch return HistoryFileError.InvalidAction;
        if (action_tag == .none) return HistoryFileError.InvalidAction;

        snodes.appendAssumeCapacity(.{
            .parent_index = parent_index,
            .action_tag = action_tag,
            .action = undefined,
            .key = undefined,
        });
    }

    // Finally read node actions
    std.debug.assert(snodes.items.len == total_nodes);
    for (snodes.items) |*node_tmp| {
        const line = try f_reader.takeDelimiter('\n') orelse return HistoryFileError.UnexpectedEndOfFile;
        var line_reader: std.Io.Reader = .fixed(line);

        switch (node_tmp.action_tag) {
            .none => unreachable, // Should have been checked already
            .load => {
                node_tmp.action = .load;
                if (line.len > 0) return HistoryFileError.UnexpectedField;
            },
            .stencil => {
                const boundary_str = try line_reader.takeDelimiter(',') orelse return HistoryFileError.UnexpectedEndOfLine;
                const position_str = try line_reader.takeDelimiter(',') orelse return HistoryFileError.UnexpectedEndOfLine;
                const weights_str_raw = try line_reader.takeDelimiter(']') orelse return HistoryFileError.UnexpectedEndOfLine; // Weights is csv, so don't take ','
                if (line_reader.seek != line.len) return HistoryFileError.UnexpectedField;

                if (weights_str_raw[0] != '[') return HistoryFileError.InvalidStencil;
                const weights_str = weights_str_raw[1..];

                const boundary = utils.enumFromString(act.Stencil.Boundary, boundary_str) catch return HistoryFileError.InvalidAction;
                const position = utils.enumFromString(act.Stencil.Position, position_str) catch return HistoryFileError.InvalidAction;
                const n_weights = std.mem.countScalar(u8, weights_str, ',') + 1;
                const weights = try history.seriez.arena.alloc(f64, n_weights);
                var weight_reader: std.Io.Reader = .fixed(weights_str);
                for (weights) |*weight| {
                    const weight_str = try weight_reader.takeDelimiter(',') orelse return HistoryFileError.InvalidAction;
                    weight.* = try std.fmt.parseFloat(f64, weight_str);
                }

                node_tmp.action = .{
                    .stencil = act.Stencil{
                        .boundary = boundary,
                        .position = position,
                        .weights = weights,
                    },
                };
            },
        }
    }

    // Check the file ended
    if (f_reader.peekByte()) |_| {
        return HistoryFileError.UnexpectedLines;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }

    // Insert nodes in history tree to get their keys.
    // We can't relate them yet since we need to ensure they *all* have keys.
    for (snodes.items) |*snode| {
        snode.key = try history.all.insertBounded(.{ .action = snode.action });
    }

    // Now that all nodes have keys, we can relate them
    for (snodes.items, 0..) |*snode, i| {
        const node = history.all.get(snode.key).?;
        if (snode.parent_index == i) {
            node.parent = null;
            try history.roots.append(history.seriez.arena, snode.key);
        } else {
            const parent_key = snodes.items[snode.parent_index].key;
            node.parent = parent_key;
            const parent_node = history.all.get(parent_key).?;
            try parent_node.children.append(history.seriez.arena, snode.key);
        }
    }

    // Check the saved state had a root node
    if (history.roots.items.len < 1) return HistoryFileError.NoRootNode;

    // Set the live node to something sensible
    history.live = history.roots.items[0];
}

/// Errors if the node is not a valid root node.
/// Criteria for a valid root node:
///     1. Exists in the list of roots.
///     2. Does not have a parent.
///     3. Has a non-stale time-series.
fn testIsValidRootNode(history: *History, key: NodeKey) !void {
    const error_invalid = error.RootNodeInvalid;
    _ = utils.findStruct(NodeKey, history.roots.items, key) orelse return error_invalid;

    const root = history.all.get(key) orelse return error_invalid;
    if (root.parent != null) return error_invalid;

    const data = root.data orelse return error_invalid;
    if (data.stale) return error_invalid;
    if (data.type != .series) return error_invalid;
}

/// Materialises a node, traversing and computing upstream when needed.
/// Noop for fresh nodes.
pub fn materialiseNode(history: *History, key: NodeKey) !RefreshStats {
    const node = history.all.get(key) orelse return HistoryError.ExpiredKey;
    if (node.data) |data| if (!data.stale) return .{};

    const ancestors = try history.walkUpstream(key);
    std.debug.assert(std.meta.eql(ancestors[ancestors.len - 1], key));

    // ancestors contains node itself, so planned computations is one fewer than len
    var stats: RefreshStats = .{ .planned = ancestors.len - 1 };

    // Find closest ancestor that has fresh data, everything upstream can be skipped
    var closest: NodeKey = undefined;
    for (ancestors, 0..) |ancestor, skipped| {
        const node_ancestor = history.all.get(ancestor).?;
        if (node_ancestor.data) |data| {
            if (!data.stale) {
                closest = ancestor;
                stats.skipped = skipped;
            }
        }
    }

    // Assert we actually found a fresh ancestor (worst case is root node). Best case is 2nd-last node.
    std.debug.assert(history.all.get(closest) != null);
    std.debug.assert(stats.skipped < ancestors.len - 1);

    stats.materialised = try history.computeNodesQueue(ancestors[stats.skipped..]);
    return stats;
}

/// Refreshes *all* nodes downstream of `key`, regardless whether they are fresh or not.
/// Selected node must have fresh data.
pub fn refreshDownstream(history: *History, key: NodeKey) !RefreshStats {
    const node = history.all.get(key) orelse return HistoryError.ExpiredKey;
    if (node.data == null or node.data.?.stale) return HistoryError.NoFreshData;

    const descendents = try history.walkDownstream(key);
    if (descendents.len == 1) return .{};

    // descendents contains node itself, so planned computations is one fewer than len
    var stats: RefreshStats = .{ .planned = descendents.len - 1 };

    stats.materialised = try history.computeNodesQueue(descendents);
    return stats;
}

/// Computes the nodes in the queue.
/// Asserts the parent of a node is found at a lower index.
/// Asserts the queue contains at least 2 nodes (the parent and the child).
/// Asserts that all except the 1st node have parents.
/// Branch points and last in queue are materialised.
fn computeNodesQueue(history: *History, queue: []NodeKey) !usize {
    std.debug.assert(queue.len >= 2);

    var materialised: usize = 0;

    const arena = history.seriez.arena;
    var y_child: std.ArrayList(f64) = undefined;

    // If >=2 computations, use 2 rotating buffers.
    if (queue.len == 2) {
        const node_parent = history.all.get(queue[0]).?;
        const node_child = history.all.get(queue[1]).?;
        std.debug.assert(std.meta.eql(node_child.parent.?, queue[0]));
        y_child = try act.applyActionRaw(
            arena,
            node_parent.data.?.y,
            null,
            node_child.action,
        );
    } else {
        // Setup the parent buffer and fill both with "root" data
        var y_parent: std.ArrayList(f64) = undefined;
        defer y_parent.deinit(arena);
        {
            const root = history.all.get(queue[0]).?;
            y_parent = try root.data.?.y.clone(arena);
            y_child = try root.data.?.y.clone(arena);
        }

        // Loop through the queue in .{parent, child} pairs, noting that parent is
        // not necessarily the parent depending on how the queue was constructed.
        const parents, const children = .{
            queue[0 .. queue.len - 1],
            queue[1..],
        };
        for (parents, children) |parent, child| {
            const node_child = history.all.get(child).?;

            // Child from last iter is the parent this iter.
            y_parent, y_child = .{ y_child, y_parent };
            y_child.shrinkRetainingCapacity(0);

            // In case the new child's parent is an earlier node, find the actual parent
            if (!std.meta.eql(node_child.parent, parent)) {
                const parent_index = utils.findStruct(NodeKey, queue, node_child.parent.?).?;
                const node_parent = history.all.get(queue[parent_index]).?;
                @memcpy(y_parent.items, node_parent.data.?.y.items);
            }

            y_child = try act.applyActionRaw(
                arena,
                y_parent,
                y_child,
                node_child.action,
            );

            // If the child node is a branch point or tagged node, try to memoise the data
            if (node_child.children.items.len > 1 or history.tagged.contains(child)) {
                if (y_child.clone(arena)) |y_clone| {
                    node_child.data = .{
                        .x = null,
                        .y = y_clone,
                        .stale = false,
                        .type = .series,
                    };
                    materialised += 1;
                } else |err| {
                    log.err(
                        "Failed to materialise branch point due to the follwoing error:\n{s}\n",
                        .{@errorName(err)},
                    );
                }
            }
        }

        return materialised;
    }

    // Materialise the last in queue
    const node_last = history.all.get(queue[queue.len - 1]).?;
    node_last.data = .{
        .x = null,
        .y = y_child,
        .stale = false,
        .type = .series,
    };

    materialised += 1;
    return materialised;
}

/// Resets the history by deleting all nodes and their data
pub fn reset(history: *History) void {
    const arena = history.seriez.arena;

    {
        var iterator = history.all.keyIterator();
        while (iterator.next()) |key| {
            var node = history.all.remove(key).?;
            node.deinit(arena);
        }
    }
    history.live = undefined;
    history.roots.shrinkRetainingCapacity(0);
    {
        var iterator = history.tagged.valueIterator();
        while (iterator.next()) |value_ptr| {
            const tag_name = value_ptr.*;
            arena.free(tag_name);
        }
        history.tagged.clearRetainingCapacity();
    }
}

const _DebugOpts = struct {
    value: bool = true,
};

fn _debugKey(history: *History, key: NodeKey, opts: _DebugOpts) void {
    if (history.all.get(key)) |node| {
        log.debug("key: {}\n", .{key});
        if (opts.value) {
            log.debug("node: {}\n", .{node});
        }
    } else {
        log.debug("Key {} expired\n", .{key});
    }
}
fn _debugKeys(history: *History, keys: []NodeKey, opts: _DebugOpts) void {
    for (keys, 0..) |key, i| {
        log.debug("{} ", .{i});
        history._debugKey(key, opts);
    }
}

fn _debugRoots(history: *History, opts: _DebugOpts) void {
    history._debugKeys(history.roots.items, opts);
}

fn _debugAll(history: *History, opts: _DebugOpts) void {
    var iterator = history.all.keyIterator();
    var i: usize = 0;
    while (iterator.next()) |key| : (i += 1) {
        const node = history.all.get(key).?;
        log.debug("key {}: {}\n", .{ i, key });
        if (opts.value) {
            log.debug("node: {}\n", .{node});
        }
    }
}
