const std = @import("std");
const testing = std.testing;
const Seriez = @import("seriez").Seriez;

const allocator = testing.allocator;
const io = std.testing.io;

var state_buf: [4096]u8 = undefined;

const csv_no_header = "./tests/csv_data/no_header.csv";
const history_simple_mov_avg = "tests/history_data/simple_mov_avg.seriez";
test "load simple moving average" {
    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const seriez = try arena.create(Seriez);
    try seriez.init(io, allocator);
    defer seriez.deinit(.{});

    try seriez.loadHistory(history_simple_mov_avg);
}
