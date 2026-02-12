//! Minimal file logger
const std = @import("std");

var file: std.Io.File = undefined;
var writer: std.Io.File.Writer = undefined;
var interface: *std.Io.Writer = undefined;
var buf: [1024]u8 = undefined;

pub const Logger = @This();
pub fn init(io: std.Io, opts: struct {
    prefix: []const u8 = "./",
    sub_path: []const u8 = "log.txt",
}) !void {
    var name_buf: [1024]u8 = undefined;
    var name_writer: std.Io.Writer = .fixed(&name_buf);
    try name_writer.writeAll(opts.prefix);
    try name_writer.writeAll(opts.sub_path);
    file = try std.Io.Dir.cwd().createFile(io, name_writer.buffered(), .{ .truncate = true });
    writer = file.writer(io, &buf);
    interface = &writer.interface;
}

pub fn deinit(io: std.Io) void {
    file.close(io);
}

pub fn debug(comptime fmt: []const u8, args: anytype) void {
    interface.print("debug: " ++ fmt, args) catch {};
    interface.flush() catch {};
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    interface.print("error: " ++ fmt, args) catch {};
    interface.flush() catch {};
}
