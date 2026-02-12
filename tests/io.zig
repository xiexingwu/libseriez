const std = @import("std");
const utils = @import("utils");
const log = utils.log;
const testing = std.testing;
const Seriez = @import("seriez").Seriez;

const allocator = testing.allocator;
const io = std.testing.io;

const paths = struct {
    const tests = "tests/";

    const csv = "csv_data/";
    const csv_no_header = csv ++ "no_header.csv";

    const hist = "history_data/";
    const hist_flat_centre_mov_avg = hist ++ "flat_centre_mov_avg.seriez";
    const expected_flat_centre_mov_avg = hist ++ "expected_no_header_simple_mov_avg.csv";
};

test "load history: simple moving average" {
    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const seriez = try arena.create(Seriez);
    try seriez.init(io, allocator, .{ .log_file = "test_load_history.log" });
    defer seriez.deinit(.{});

    // Once we load history, we expect the live node to be a root node
    const history_path = paths.tests ++ paths.hist_flat_centre_mov_avg;
    try seriez.loadHistoryFile(history_path);
    {
        const live_key = seriez.history.live;
        try std.testing.expect(utils.findStruct(Seriez.NodeKey, seriez.history.roots.items, live_key) != null);
        const live_node_maybe = seriez.history.all.get(live_key);
        try std.testing.expect(live_node_maybe != null);
        try std.testing.expectEqual(null, live_node_maybe.?.parent);
        try std.testing.expectEqual(.load, live_node_maybe.?.action);
        try std.testing.expectEqual(null, live_node_maybe.?.data);
    }

    // Test the history on data
    const csv_path = paths.tests ++ paths.csv_no_header;
    try seriez.loadCsvFileActive(csv_path);
    _ = try seriez.refreshDownstreamActive();
    const child = try seriez.setActiveChild(0);
    const node_child = seriez.history.all.get(child).?;

    // Load the expected data for comparison
    const expected_data = @embedFile(paths.expected_flat_centre_mov_avg);
    var reader: std.Io.Reader = .fixed(expected_data);
    var data_buf: [64]f64 = undefined;
    var data: std.ArrayList(f64) = .initBuffer(&data_buf);
    while (try reader.takeDelimiter('\n')) |line| {
        data.appendAssumeCapacity(try std.fmt.parseFloat(f64, line));
    }

    const tolerance: f64 = 0.01;
    for (data.items, node_child.data.?.y.items) |expected, actual| {
        try testing.expectApproxEqRel(expected, actual, tolerance);
    }
}

test "dump history: simple moving average" {
    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const seriez = try arena.create(Seriez);
    try seriez.init(io, allocator, .{ .log_file = "test_dump_history.log" });
    defer seriez.deinit(.{});

    // Load dummy data
    const dummy_csv = "1,1";
    var dummy_reader: std.Io.Reader = .fixed(dummy_csv);
    try seriez.loadCsvActive(&dummy_reader);

    // Setup & apply the mov avg
    const one_third: f64 = 1.0 / 3.0;
    var weights = [_]f64{ one_third, one_third, one_third };
    const child = try seriez.applyActionActive(.{ .stencil = .{
        .boundary = .flat,
        .position = .centre,
        .weights = &weights,
    } });
    const node = seriez.history.all.get(child).?;
    log.debug("child action: {}\n", .{node.action});

    // Dump results to a buffer for comparison
    var dump_buf: [1024]u8 = undefined;
    var dump_writer: std.Io.Writer = .fixed(&dump_buf);
    try seriez.dumpHistory(&dump_writer);

    const expected_file = paths.hist_flat_centre_mov_avg;
    const expected_dump = @embedFile(expected_file);

    try testing.expectEqualStrings(expected_dump, dump_writer.buffered());
}
