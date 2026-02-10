const std = @import("std");
const Seriez = @import("seriez").Seriez;
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    // This is appropriate for anything that lives as long as the process.
    const arena: std.mem.Allocator = init.arena.allocator();

    // Accessing command line arguments:
    const args = try init.minimal.args.toSlice(arena);

    // In order to do I/O operations need an `Io` instance.
    const io = init.io;

    // Stdout is for the actual output of your application, for example if you
    // are implementing gzip, then only the compressed bytes should be sent to
    // stdout, not any debugging messages.
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    const seriez = arena.create(Seriez) catch |err| {
        std.debug.print("Out of Memory trying to initialise AppState.\n", .{});
        return err;
    };
    try seriez.init(io, arena);
    defer seriez.deinit(.{});

    try seriez.loadCsv(args[1]);
    try seriez.dumpCsvActive("out/out.csv");
    const action = try seriez.commonAction(.moving_avg, 3);
    _ = try seriez.applyActionLive(action);
    try seriez.dumpCsvActive("out/out3.csv");

    const hist_path = "out/hist.seriez";
    seriez.dumpHistory(hist_path) catch |err| switch (err) {
        std.Io.File.OpenError.PathAlreadyExists => {
            std.debug.print("Already exists. Try forced dump.\n", .{});
            try seriez.dumpHistoryForce(hist_path);
        },
        else => return err,
    };

    try stdout_writer.flush(); // Don't forget to flush!
}
