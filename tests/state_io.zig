const std = @import("std");
const testing = std.testing;
const Seriez = @import("seriez").Seriez;

const csv_no_header = "./tests/csv_data/no_header.csv";
const allocator = testing.allocator;
const io = std.Io.Threaded.init_single_threaded;

const state_mov_avg = @embedFile("./tests/state_data/mov_avg.seriez");
var state_buf: [4096]u8 = undefined;

test "simple moving average" {
    const seriez = try allocator.create(Seriez);
    seriez.init(io, allocator);
    defer seriez.deinit(.{});

    // Setup state to do a single simple moving average
    try seriez.loadCsv(csv_no_header);
    const action = try seriez.commonAction(.moving_avg, 3);
    try seriez.applyTransform(action);

    
}
