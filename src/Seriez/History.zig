//! The data structure for the application's history
//! Instantiate as:
//!     const History = import("./History.zig").History;
//!     const history = try allocator.create(History);
//!     history.init(...);
const std = @import("std");
const SlotMapNode = @import("utils").SlotMap(HistoryNode);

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

pub fn init(history: *History, seriez: *Seriez) !void {
    const max_history = 512;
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

fn dumpHistory(history: *History, file_path: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(
        history.seriez.io,
        file_path,
        .{ .mode = .write_only },
    );
    defer file.close(history.seriez.io);

    var file_writer = file.writer();
    const writer = &file_writer.interface;

    // Header
    const version = 0;
    const nodes_map = history.all;
    writer.print("{d},{d}\n", .{ nodes_map.size, version });

    // Use a map to re-index nodes so the indices are continuous
    const index_map: std.AutoHashMap(NodeKey, usize) = .init(history.seriez.arena);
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
    key_iter.index = 0;
    while (key_iter.next()) |key| {
        const node = nodes_map.get(key).?;
        writer.print(
            "{[parent]d},{[tag]s}\n",
            .{
                .parent = index_map.get(node.parent orelse key).?, // Root nodes are serialized as their own parent
                .tag = @tagName(node.action),
            },
        );
    }

    // Reset iterator and write node actions
    key_iter.index = 0;
    while (key_iter.next()) |key| {
        const node = nodes_map.get(key).?;
        const action = node.action;
        switch (action) {
            .none, .load => writer.write("\n"),
            .stencil => {
                writer.print(
                    "{[b]s},{[p]s},",
                    .{
                        .b = @tagName(action.boundary),
                        .p = @tagName(action.position),
                    },
                );
                writer.write("[");
                for (action.weights, 1..) |w, i| {
                    writer.print("{d.3}", .{w});
                    if (i < action.weights.len) writer.write(",");
                }
                writer.write("]\n");
            },
        }
        writer.print(
            "{[parent]d},{[tag]s}\n",
            .{
                .parent = index_map.get(node.parent orelse key), // Root nodes are serialized as their own parent
                .tag = @tagName(node.action),
            },
        );
    }
}
