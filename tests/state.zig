const std = @import("std");
const utils = @import("utils");
const log = utils.log;
const testing = std.testing;
const Seriez = @import("seriez").Seriez;


const allocator = testing.allocator;
const io = std.testing.io;

test "state management: user-facing" {
    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const seriez = try arena.create(Seriez);
    try seriez.init(io, allocator, .{});
    defer seriez.deinit(.{});
}

test "state management: internal" {
    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const seriez = try arena.create(Seriez);
    try seriez.init(io, allocator, .{});
    defer seriez.deinit(.{});

    const hist = &seriez.history;
    _ = hist;
}


