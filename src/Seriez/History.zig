//! The data structure for the application's history
//! Instantiate as:
//!     const History = import("./History.zig").History;
//!     const history = try allocator.create(History);
//!     history.init(...);
const std = @import("std");
const utils = @import("utils");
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
tagged: std.ArrayList(NodeKey),

pub const History = @This();

const Tagged = struct {
    key: SlotMapNode.Key,
    name: []u8,
};

const HistoryFileError = error{
    NotEnoughNodes,
    ExceededMaxNodes,
    InvalidAction,
    InvalidStencil,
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

    history.all = try SlotMapNode.initCapacity(arena, max_history);
    history.roots = try std.ArrayList(NodeKey).initCapacity(arena, 1);
    history.tagged = try std.ArrayList(NodeKey).initCapacity(arena, 0);

    const key_root = try history.all.insertBounded(.empty);
    history.roots.appendAssumeCapacity(key_root);
    history.live = key_root;
}

/// TODO
fn createTagActive() !void {}
fn renameTagActive() !void {}
fn deleteTagActive() !void {}

/// Dump history file.
/// Text schema:
/// Line 1: N (number of nodes)
/// Line 2 - N+1: Each line describes a node
///     <parent_index>,<action_tag_enum>
/// Line N+2 - 2N+1: Each line describes the action payload
///     case load:
///         empty line
///     case stencil:
///         <boundary_enum>,<position_enum>,[weights_csv]
//     case binary (constant):
//         <operation_enum>,float
//     case binary (node):
//         <operation_enum>,uint
pub fn dumpHistory(
    history: *History,
    file_path: []const u8,
    flags: std.Io.File.CreateFlags,
) !void {
    const file = try std.Io.Dir.cwd().createFile(
        history.seriez.io,
        file_path,
        flags,
    );
    defer file.close(history.seriez.io);

    var file_buf: [1024]u8 = undefined;
    var file_writer = file.writer(history.seriez.io, &file_buf);
    const writer = &file_writer.interface;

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
                .parent = index_map.get(node.parent orelse key).?, // Root nodes are serialized as their own parent
                .tag = @tagName(node.action),
            },
        );
    }

    // Reset iterator and write node actions
    key_iter.reset();
    while (key_iter.next()) |key| {
        std.debug.print("key {}\n", .{key});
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
                    try writer.print("{d:.3}", .{w});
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
pub fn loadHistory(history: *History, file_path: []const u8) !void {
    // Check history is clean and clear out the default node
    if (history.all.size != 1) return HistoryFileError.HistoryNotEmpty;
    const root = history.all.get(history.live) orelse return HistoryFileError.HistoryNotEmpty;
    if (root.action != .none) return HistoryFileError.HistoryNotEmpty;
    _ = history.all.remove(history.live).?;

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
            .load => if (line.len > 0) return HistoryFileError.UnexpectedField,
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
    // const keys_buf: [max_nodes]History.NodeKey = undefined;
    // var keys: std.ArrayList(History.NodeKey) = .initBuffer(&keys_buf);
    for (snodes.items) |*snode| {
        snode.key = try history.all.insertBounded(.{ .action = snode.action });
    }

    // Now that all nodes have keys, we can relate them
    for (snodes.items, 0..) |*snode, i| {
        const node = history.all.get(snode.key).?;
        if (snode.parent_index == i) {
            node.parent = null;
        } else {
            const parent_key = snodes.items[snode.parent_index].key;
            const parent_node = history.all.get(parent_key).?;
            try parent_node.children.append(history.seriez.arena, snode.key);
        }
    }
}
