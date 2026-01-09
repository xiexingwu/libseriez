//! The application state
//! Instantiate as:
//!     const state = try allocator.create(AppState);
//!     state.init(allocator);
const std = @import("std");
const stderr = std.Io.File.stderr();
const Allocator = std.mem.Allocator;

const AppState = @This();
arena_allocator: std.heap.ArenaAllocator,
arena: std.mem.Allocator,
io: std.Io,

history: *History,
history_active: *History,

pub fn init(self: *AppState, args: struct {
    allocator: Allocator,
    io: std.Io,
}) void {
    self.arena_allocator = std.heap.ArenaAllocator.init(args.allocator);
    self.arena = self.arena.allocator();

    self.history = self.arena.create(History) catch {
        stderr.write("Out of Memory trying to initialise History.");
    };
    self.history.* = .{
        .parent = null,
        .children = null,
        .action = .void,
    };
    self.history_active = self.history;
}

pub fn deinit(self: *AppState, opts: struct {
    write_history: bool = false,
}) void {
    if (opts.write_history) {
        unreachable;
    }
    self.arena_allocator.reset(.{.free_all});
    self.arena_allocator.deinit();
}

const Action = union(ActionTag) {
    const ActionTag = enum {
        none,
        stencil,
    };
    none: void,
    stencil: []u8,
};

const History = struct {
    parent: ?History,
    children: ?[]History,
    action: Action,
};

pub fn applyTransform(self: *AppState, action: Action) void {
    switch (action) {
        .none => unreachable,
        .stencil => {},
    }

    const history_new = self.arena.create(History) catch {
        stderr.write("Out of Memory trying to create new history.\n");
        // TODO: shutdown gracefully
        self.deinit(.{ .write_history = true });
        unreachable;
    };

    history_new.* = .{
        .parent = self.history_active,
        .children = null,
        .action = action,
    };
    self.history_active = history_new;
}
